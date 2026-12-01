-- Rewrites into written style (issue #16) on Kotobae's texts: how many suggestions a check shows
-- by default, how many S would add, whether quoted dialogue is rewritten, and whether an error is
-- fixed in view, hidden behind S, or missed. The cases file is a JSON array of
-- { id, kind = "casual"|"errors", text, quotes?, errors? }, where `quotes` and `errors` are UTF-8
-- byte ranges { from, to } of the text. tests/fixtures/written-style.json holds 8 casual texts and
-- 16 texts with 30 errors, taken by id from Kotobae's graded corpus (tools/jev-eval/corpus).
-- Casual cases are sent `--runs` times (default 3), error cases once, in the numbered form
-- ai-polish uses for Japanese, streamed as the plugin does.
--
--   nvim -l scripts/spoken-live.lua <cases.json> <report.json> [--runs 3] [--max-usd 0.5] [--dry-run]
--
-- The plugin is loaded from this script's checkout, so a copy run from a checkout of an earlier
-- version measures that version's prompt; it has no `spoken` category and shows every fix.
--
-- Paid: GEMINI_API_KEY must be set. An existing report is scored without sending.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
local config = require("ai-polish.config")
local gemini = require("ai-polish.gemini")
local numbered = require("ai-polish.numbered")
local text = require("ai-polish.text")
local units = require("ai-polish.units")
config.setup({})

local IN_FLIGHT = 4

local function read(path)
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
end

local function option(name, default)
  for i, a in ipairs(arg) do
    if a == name then
      return arg[i + 1]
    end
  end
  return default
end

local cases = read(assert(arg[1], "pass the cases file"))
local out = assert(arg[2], "pass the report file")
local runs = tonumber(option("--runs", "3"))
-- Stop sending once the reported tokens reach this spend; requests in flight still finish.
local max_usd = tonumber(option("--max-usd", "inf"))
local price = config.pricing(config.options.model)
local function cost_of(usage)
  usage = usage or {}
  return (usage.promptTokenCount or 0) / 1e6 * price.input_per_mtok
    + ((usage.candidatesTokenCount or 0) + (usage.thoughtsTokenCount or 0)) / 1e6 * price.output_per_mtok
end

local function overlaps(s, r)
  return s.start < r.to and r.from < s.finish
end

local function spoken(s)
  return s.category == "spoken"
end

local report
if vim.uv.fs_stat(out) then
  report = read(out)
else
  local queue = {}
  for _, c in ipairs(cases) do
    for _ = 1, c.kind == "casual" and runs or 1 do
      queue[#queue + 1] = c
    end
  end
  local est = text.estimate(
    vim.tbl_map(function(c)
      return { text = c.text }
    end, queue),
    price
  )
  print(("%d cases, %d requests, about $%.3f by the plugin's estimate"):format(#cases, #queue, est.cost_usd))
  if vim.tbl_contains(arg, "--dry-run") then
    return
  end
  report = {}
  local spent, next_i, running, sent = 0, 1, 0, 0
  local function pump()
    while running < IN_FLIGHT and next_i <= #queue and spent < max_usd do
      local c = queue[next_i]
      next_i, running, sent = next_i + 1, running + 1, sent + 1
      local split = units.split(c.text)
      local got, row, t0 = {}, { id = c.id, kind = c.kind }, vim.uv.hrtime()
      gemini.proofread_stream(c.text, { split = split, language = "ja" }, function(sugs)
        row.first = row.first or (vim.uv.hrtime() - t0) / 1e9
        vim.list_extend(got, sugs)
      end, function(err, usage)
        row.seconds, row.error, row.usd = (vim.uv.hrtime() - t0) / 1e9, err, cost_of(usage)
        spent = spent + row.usd
        local placed, dropped = numbered.place_all(c.text, split, got)
        row.dropped = dropped
        row.suggestions = vim.tbl_map(function(s)
          return { start = s.start, finish = s.finish, before = s.before, after = s.after[1], category = s.category }
        end, placed)
        report[#report + 1] = row
        running = running - 1
        pump()
      end)
    end
  end
  pump()
  vim.wait(1800000, function()
    return #report == sent and (next_i > #queue or spent >= max_usd)
  end, 50)
  vim.fn.writefile({ vim.json.encode(report) }, out)
end

local by_id = {}
for _, c in ipairs(cases) do
  by_id[c.id] = c
end

local function median(xs)
  table.sort(xs)
  return #xs > 0 and xs[math.ceil(#xs / 2)] or 0
end

local casual = { checks = 0, shown = 0, rewrites = 0, quoted = 0, quote_checks = 0, first = {} }
local errors = { checks = 0, total = 0, fixed = 0, hidden = 0, missed = 0, other = 0, first = {} }
local usd, failed = 0, 0
local rewrites_seen = {}
for _, r in ipairs(report) do
  usd = usd + (r.usd or 0)
  local c = by_id[r.id]
  if r.error or not c then
    failed = failed + 1
  else
    local t = c.kind == "casual" and casual or errors
    t.checks = t.checks + 1
    t.first[#t.first + 1] = r.first or r.seconds
    if c.kind == "casual" then
      for _, s in ipairs(r.suggestions) do
        if spoken(s) then
          casual.rewrites = casual.rewrites + 1
          rewrites_seen[#rewrites_seen + 1] = ("%s: %s→%s"):format(r.id, s.before, s.after)
        else
          casual.shown = casual.shown + 1
        end
      end
      if #(c.quotes or {}) > 0 then
        casual.quote_checks = casual.quote_checks + 1
        local touched = vim.iter(r.suggestions):any(function(s)
          return vim.iter(c.quotes):any(function(q)
            return overlaps(s, q)
          end)
        end)
        casual.quoted = casual.quoted + (touched and 1 or 0)
      end
    else
      for _, e in ipairs(c.errors) do
        errors.total = errors.total + 1
        local on = vim.tbl_filter(function(s)
          return overlaps(s, e)
        end, r.suggestions)
        local shown = vim.iter(on):any(function(s)
          return not spoken(s)
        end)
        local key = shown and "fixed" or (#on > 0 and "hidden" or "missed")
        errors[key] = errors[key] + 1
        if key == "hidden" then
          print(("hidden behind S: %s %s"):format(r.id, e.text or ""))
        end
      end
      for _, s in ipairs(r.suggestions) do
        local on_error = vim.iter(c.errors):any(function(e)
          return overlaps(s, e)
        end)
        if not on_error and not spoken(s) then
          errors.other = errors.other + 1
        end
      end
    end
  end
end

print("rewrites into written style on casual texts:")
for _, line in ipairs(rewrites_seen) do
  print("  " .. line)
end
print(
  (
    "casual: %d checks, shown %.2f per check, with S %.2f more per check, "
    .. "quoted dialogue rewritten %d/%d, first suggestion %.2f s (median)"
  ):format(
    casual.checks,
    casual.shown / math.max(casual.checks, 1),
    casual.rewrites / math.max(casual.checks, 1),
    casual.quoted,
    casual.quote_checks,
    median(casual.first)
  )
)
print(
  (
    "errors: %d checks, %d errors: fixed in view %d, hidden behind S %d, missed %d; "
    .. "other shown suggestions %d; first suggestion %.2f s (median)"
  ):format(
    errors.checks,
    errors.total,
    errors.fixed,
    errors.hidden,
    errors.missed,
    errors.other,
    median(errors.first)
  )
)
print(("failed requests %d, spent $%.3f"):format(failed, usd))
