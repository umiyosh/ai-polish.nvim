-- Checks proofreading quality the way :AiPolish asks Gemini (numbered Japanese text, streamed),
-- to compare two versions of the plugin on the same texts (issue #53). Each text is sent `--runs`
-- times (default 1); `--kinds` keeps only the texts of those kinds ("correct", "real-word", ...).
--
-- Cases are JSON arrays in either form:
--   Kotobae's tools/proofread-probe/cases.json: { id, kind, text, expect = { before, after } }
--     (`expect` absent for a text with nothing wrong; `after` may be a list)
--   tests/fixtures/real-word-errors.json: { id, text, wrong, right }
-- A text counts as found when a suggestion shown by default (not a rewrite into written style,
-- and placed in the text) has `expect.before` in its `before` and writes `expect.after`, as
-- Kotobae's probe scores it. A text with nothing wrong counts a false alarm when any suggestion
-- is shown. Gemini's answer text is read here too, so both versions are judged the same way on
-- whether an answer could be read and how many suggestions lacked their text or their fix.
--
--   nvim -l scripts/proofread-probe-live.lua <report.json> --cases a.json[,b.json] [--plugin DIR]
--        [--runs 1] [--kinds k1,k2] [--concurrency 4] [--max-usd 0.2] [--dry-run]
--   nvim -l scripts/proofread-probe-live.lua --compare <before.json> <after.json>
--
-- `--plugin` loads the plugin from DIR instead of this checkout, e.g. an export of master.
-- Paid: GEMINI_API_KEY must be set. An existing report is not sent again.

local function option(name, default)
  for i, a in ipairs(arg) do
    if a == name then
      return arg[i + 1]
    end
  end
  return default
end

local function read(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
end

local function median(xs)
  xs = vim.tbl_filter(function(x)
    return x ~= vim.NIL and x ~= nil
  end, xs)
  table.sort(xs)
  if #xs == 0 then
    return 0
  end
  local m = math.floor(#xs / 2)
  return #xs % 2 == 1 and xs[m + 1] or (xs[m] + xs[m + 1]) / 2
end

---Whether the default view shows a fix of the expected error.
local function found(c, shown)
  local afters = type(c.expect.after) == "table" and c.expect.after or { c.expect.after }
  for _, s in ipairs(shown) do
    local at = s.before:find(c.expect.before, 1, true)
    for _, a in ipairs(at and s.after or {}) do
      for _, want in ipairs(afters) do
        if a:find(want, 1, true) or s.before:sub(1, at - 1) .. want .. s.before:sub(at + #c.expect.before) == a then
          return true
        end
      end
    end
  end
  return false
end

---Scores one report: one row per text.
local function score(report)
  local t = { found = 0, errors = 0, kinds = {}, alarms = 0, clean = 0, unparsed = 0, failed = 0 }
  t.missing_fields, t.unlocatable, t.with_rewrites, t.hidden = 0, 0, 0, {}
  local first_byte, first, total, usd = {}, {}, {}, 0
  for _, r in ipairs(report) do
    usd = usd + (r.usd or 0)
    if r.error then
      t.failed = t.failed + 1
    end
    t.unparsed = t.unparsed + (r.unparsed and 1 or 0)
    t.missing_fields = t.missing_fields + (r.missing_fields or 0)
    t.unlocatable = t.unlocatable + (r.dropped or 0)
    first_byte[#first_byte + 1], first[#first + 1], total[#total + 1] = r.first_byte, r.first, r.seconds
    local shown = vim.tbl_filter(function(s)
      return s.category ~= "spoken"
    end, r.suggestions or {})
    local rewrites = #(r.suggestions or {}) - #shown
    t.with_rewrites = t.with_rewrites + (rewrites > 0 and 1 or 0)
    if r.expect then
      t.errors = t.errors + 1
      local k = t.kinds[r.kind] or { 0, 0 }
      t.kinds[r.kind] = k
      k[2] = k[2] + 1
      if found(r, shown) then
        t.found, k[1] = t.found + 1, k[1] + 1
      elseif
        vim.iter(r.suggestions or {}):any(function(s)
          return s.category == "spoken" and s.before:find(r.expect.before, 1, true) ~= nil
        end)
      then
        t.hidden[#t.hidden + 1] = r.id
      end
    else
      t.clean = t.clean + 1
      t.alarms = t.alarms + (#shown > 0 and 1 or 0)
    end
  end
  t.first_byte, t.first, t.total, t.usd = median(first_byte), median(first), median(total), usd
  return t
end

---The rewrites into written style of each run of each text: { [id] = { "a→b / c→d", ... } }.
local function rewrites_by_id(report)
  local out = {}
  for _, r in ipairs(report) do
    local run = {}
    for _, s in ipairs(r.suggestions or {}) do
      if s.category == "spoken" then
        run[#run + 1] = ("%s→%s"):format(s.before, s.after[1])
      end
    end
    table.sort(run)
    out[r.id] = out[r.id] or { text = r.text }
    table.insert(out[r.id], #run > 0 and table.concat(run, " / ") or "（なし）")
  end
  return out
end

local function compare(before_path, after_path)
  local before, after = read(before_path), read(after_path)
  local b, a = score(before), score(after)
  local function row(name, x, y, verdict)
    print(("| %s | %s | %s | %s | %s |"):format(name, x, y, type(x) == "number" and (y - x) or "", verdict or ""))
  end
  print("| | 直す前 | 直した後 | 差 | 合否 |")
  print("|---|---|---|---|---|")
  row(
    ("見つけた数（%d 件中）"):format(b.errors),
    b.found,
    a.found,
    math.abs(a.found - b.found) <= 2 and "合格（差 2 件以内）" or "不合格"
  )
  local kinds = vim.tbl_keys(b.kinds)
  table.sort(kinds)
  for _, k in ipairs(kinds) do
    row(("　%s（%d）"):format(k, b.kinds[k][2]), b.kinds[k][1], (a.kinds[k] or { 0 })[1])
  end
  row(
    ("余計な指摘（%d 件中）"):format(b.clean),
    b.alarms,
    a.alarms,
    a.alarms <= b.alarms and "合格（増えない）" or "不合格"
  )
  local unreadable_b, unreadable_a = b.unparsed + b.missing_fields, a.unparsed + a.missing_fields
  row(
    "読めない答え（答え全体＋項目の欠けた指摘）",
    unreadable_b,
    unreadable_a,
    unreadable_a <= unreadable_b and "合格（増えない）" or "不合格"
  )
  row("失敗した問い", b.failed, a.failed)
  row("位置が決まらず捨てた指摘", b.unlocatable, a.unlocatable)
  row("書き言葉への書き換えが付いた回", b.with_rewrites, a.with_rewrites)
  row("誤りが書き換えに隠れた回", #b.hidden, #a.hidden)
  row("最初の文字まで（中央値・秒）", ("%.2f"):format(b.first_byte), ("%.2f"):format(a.first_byte))
  row("最初の指摘まで（中央値・秒）", ("%.2f"):format(b.first), ("%.2f"):format(a.first))
  row("全部届くまで（中央値・秒）", ("%.2f"):format(b.total), ("%.2f"):format(a.total))
  row("費用（ドル）", ("%.3f"):format(b.usd), ("%.3f"):format(a.usd))
  print(
    "\n誤りが書き換えに隠れた文: 直す前 "
      .. table.concat(b.hidden, ", ")
      .. " / 直した後 "
      .. table.concat(a.hidden, ", ")
  )
  print("\n書き言葉への書き換えが直す前と後で違う文（回ごと）:")
  local x, y = rewrites_by_id(before), rewrites_by_id(after)
  local ids = vim.tbl_keys(y)
  table.sort(ids)
  for _, id in ipairs(ids) do
    local bx, ay = x[id] or {}, y[id]
    local sorted_b, sorted_a = vim.deepcopy(bx), vim.deepcopy(ay)
    table.sort(sorted_b)
    table.sort(sorted_a)
    if table.concat(sorted_b, "\n") ~= table.concat(sorted_a, "\n") then
      print(
        ("- %s %s\n  直す前: %s\n  直した後: %s"):format(
          id,
          ay.text,
          table.concat(bx, " ｜ "),
          table.concat(ay, " ｜ ")
        )
      )
    end
  end
end

if arg[1] == "--compare" then
  return compare(assert(arg[2], "pass the report before"), assert(arg[3], "pass the report after"))
end

local root = option("--plugin") or vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local config = require("ai-polish.config")
local gemini = require("ai-polish.gemini")
local http = require("ai-polish.http")
local numbered = require("ai-polish.numbered")
local stream = require("ai-polish.stream")
local text = require("ai-polish.text")
local units = require("ai-polish.units")
config.setup({ locale = "ja" })

local out = assert(arg[1], "pass the report file")
if vim.uv.fs_stat(out) then
  return print(out .. " exists; nothing sent")
end
local cases = {}
local kinds = option("--kinds") and vim.split(option("--kinds"), ",")
for _, path in ipairs(vim.split(assert(option("--cases"), "pass --cases"), ",")) do
  for _, c in ipairs(read(path)) do
    if c.wrong then
      c.kind, c.expect = "real-word", { before = c.wrong, after = c.right }
    end
    if not kinds or vim.tbl_contains(kinds, c.kind) then
      for _ = 1, tonumber(option("--runs", "1")) do
        cases[#cases + 1] = c
      end
    end
  end
end
local price = config.pricing(config.options.model)
local function cost_of(usage)
  usage = usage or {}
  return (usage.promptTokenCount or 0) / 1e6 * price.input_per_mtok
    + ((usage.candidatesTokenCount or 0) + (usage.thoughtsTokenCount or 0)) / 1e6 * price.output_per_mtok
end
print(("%d requests from %s, model %s"):format(#cases, root, config.options.model))
if vim.tbl_contains(arg, "--dry-run") then
  return
end

---What Gemini wrote, read apart from the plugin: whether the whole answer parses, and how many
---suggestions lack their text or their fix.
local function judge(body)
  local decoder, pieces = stream.decoder(), {}
  local events = vim.list_extend(decoder.push(body), decoder.finish())
  for _, data in ipairs(events) do
    local ok, chunk = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
    local cand = ok and type(chunk) == "table" and type(chunk.candidates) == "table" and chunk.candidates[1]
    for _, p in ipairs(cand and cand.content and cand.content.parts or {}) do
      if type(p.text) == "string" and not p.thought then
        pieces[#pieces + 1] = p.text
      end
    end
  end
  local answer = table.concat(pieces)
  local ok, whole = pcall(vim.json.decode, answer, { luanil = { object = true, array = true } })
  if not ok or type(whole) ~= "table" or type(whole.suggestions) ~= "table" then
    return answer, true, 0
  end
  local missing = 0
  for _, s in ipairs(whole.suggestions) do
    local after = type(s) == "table" and (type(s.after) == "table" and s.after or { s.after }) or {}
    local has_after = vim.iter(after):any(function(x)
      return type(x) == "string"
    end)
    if type(s) ~= "table" or type(s.before) ~= "string" or not has_after then
      missing = missing + 1
    end
  end
  return answer, false, missing
end

local report, spent, next_i, running = {}, 0, 1, 0
local concurrency = tonumber(option("--concurrency", "4"))
local max_usd = tonumber(option("--max-usd", "inf"))
-- The plugin's own request, watched on the wire for the first bytes and the whole answer. A
-- request is sent as soon as proofread_stream is called, and a retry sends the same body.
local real_stream, watched, sending = http.stream, {}, nil
http.stream = function(req, on_data, cb)
  watched[req.body] = watched[req.body] or sending
  local w = watched[req.body]
  return real_stream(req, function(bytes)
    w.first_byte = w.first_byte or w.since()
    w.body[#w.body + 1] = bytes
    on_data(bytes)
  end, cb)
end
local function pump()
  while running < concurrency and next_i <= #cases and spent < max_usd do
    local c = cases[next_i]
    next_i, running = next_i + 1, running + 1
    local chunk = text.chunk(c.text, config.options.chunk.max_chars)[1]
    local split = units.split(chunk.text)
    local row = { id = c.id, kind = c.kind, text = c.text, expect = c.expect }
    local got, t0 = {}, vim.uv.hrtime()
    local function since()
      return (vim.uv.hrtime() - t0) / 1e9
    end
    local w = { body = {}, since = since }
    sending = w
    gemini.proofread_stream(chunk.text, { filetype = "markdown", language = "ja", split = split }, function(sugs)
      row.first = row.first or since()
      vim.list_extend(got, sugs)
    end, function(err, usage)
      row.seconds, row.error, row.usd, row.first_byte = since(), err, cost_of(usage), w.first_byte
      row.usage = usage
      row.answer, row.unparsed, row.missing_fields = judge(table.concat(w.body))
      spent = spent + row.usd
      local placed, dropped = numbered.place_all(chunk.text, split, got)
      row.dropped = dropped
      row.suggestions = vim.tbl_map(function(s)
        return { start = s.start, finish = s.finish, before = s.before, after = s.after, category = s.category }
      end, placed)
      report[#report + 1] = row
      print(("%s %.1fs first byte %.1fs %s"):format(c.id, row.seconds, row.first_byte or -1, err or ""))
      running = running - 1
      pump()
    end)
  end
end
pump()
vim.wait(3600000, function()
  return running == 0 and (next_i > #cases or spent >= max_usd)
end, 50)
vim.fn.writefile({ vim.json.encode(report) }, out)
print(("%d texts, $%.3f by the reported tokens"):format(#report, spent))
