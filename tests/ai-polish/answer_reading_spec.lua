-- What the client takes out of Gemini's answers, held against a recording
-- (tests/fixtures/answer-reading-golden.json). The answers are the ones the other specs use, plus
-- the ways an answer goes wrong. Record again after a deliberate change to how answers are read:
--   AI_POLISH_RECORD=1 make test
local gemini = require("ai-polish.gemini")
local http = require("ai-polish.http")
local config = require("ai-polish.config")
local units = require("ai-polish.units")

local GOLDEN = "tests/fixtures/answer-reading-golden.json"
local RECORD = vim.env.AI_POLISH_RECORD == "1"

local TEXT = "訓練日程に確認した。"
local SPLIT = units.split(TEXT, {
  parse = function()
    return { "訓練日程に", "確認した。" }
  end,
})

local GOOD = [[{"before":"teh","after":["the"],"context_before":"","context_after":" text",]]
  .. [["message":"m","category":"typo"}]]
local STYLE = [[{"before":"good","after":["fine","nice"],"context_before":"a ","context_after":"",]]
  .. [["message":"言い換え","category":"style"}]]
local BRACKETS =
  [[{"from":1,"to":1,"before":"ロゴ","after":["ログ"],"category":"typo","message":"括弧 {x} [y] と \"引用\" と \\"}]]
local TWO_FIXES =
  [[{"from":4,"to":4,"before":"いい","after":["良い","よい"],"category":"style","message":"表記"}]]

local function answer(...)
  return ([[{"suggestions":[%s]}]]):format(table.concat({ ... }, ","))
end

---`GOOD` with fields replaced (vim.NIL removes one).
local function good_with(changes)
  local s = vim.json.decode(GOOD)
  for k, v in pairs(changes) do
    s[k] = v ~= vim.NIL and v or nil
  end
  return vim.json.encode(s)
end

local function numbered(from)
  return ([[{"from":%s,"to":2,"before":"日程に確認","after":["日程を確認"],"message":"m","category":"grammar"}]]):format(
    from
  )
end

---@type { name: string, numbered?: boolean, parts?: { text: string, thought?: boolean }[], finish?: string, usage?: table, events?: string[], body?: string }[]
local CASES = {
  { name = "context form, two fixes", parts = { { text = answer(GOOD, STYLE) } }, finish = "STOP" },
  {
    name = "numbered form, brackets and quotes in a message",
    numbered = true,
    parts = { { text = answer(BRACKETS, TWO_FIXES) } },
    finish = "STOP",
  },
  { name = "nothing to fix", parts = { { text = answer() } }, finish = "STOP" },
  {
    name = "fixes missing the text to fix or its fix",
    parts = {
      {
        text = answer(
          GOOD,
          [[{"after":["x"],"message":"m","category":"typo"}]],
          [[{"before":"text","message":"m","category":"typo"}]],
          [[{"before":"text","after":3,"message":"m","category":"typo"}]],
          [[{"before":7,"after":["x"],"message":"m","category":"typo"}]]
        ),
      },
    },
    finish = "STOP",
  },
  {
    name = "fixes the response schema would have refused",
    parts = {
      {
        text = answer(
          GOOD,
          good_with({ category = "misconversion" }),
          good_with({ category = "spoken" }),
          good_with({ category = vim.NIL }),
          good_with({ message = vim.NIL }),
          good_with({ context_before = vim.NIL }),
          good_with({ after = "the" }),
          good_with({ after = {} })
        ),
      },
    },
    finish = "STOP",
  },
  {
    name = "four candidates, a repeated one and the text itself",
    parts = {
      {
        text = answer(
          good_with({ after = { "the", "thee", "then", "them" } }),
          good_with({ after = { "teh", "the", "the" } })
        ),
      },
    },
    finish = "STOP",
  },
  {
    name = "numbered form, phrase numbers that are not integers and a written-style rewrite",
    numbered = true,
    parts = {
      {
        text = answer(
          numbered(1),
          numbered(1.5),
          numbered('"1"'),
          [[{"from":2,"to":2,"before":"確認した","after":["確認いたした"],"message":"m","category":"spoken"}]]
        ),
      },
    },
    finish = "STOP",
  },
  {
    name = "a fix that changes nothing and one with no text to fix",
    parts = { { text = answer(GOOD, good_with({ before = "the" }), good_with({ before = "" })) } },
    finish = "STOP",
  },
  { name = "an array instead of the answer object", parts = { { text = "[" .. GOOD .. "]" } }, finish = "STOP" },
  { name = "prose instead of JSON", parts = { { text = "Here are the fixes." } }, finish = "STOP" },
  {
    name = "a fix that is not JSON",
    parts = { { text = answer(GOOD, [[{"before":teh}]], STYLE) } },
    finish = "STOP",
  },
  {
    name = "cut off by the output limit",
    parts = { { text = [[{"suggestions":[]] .. GOOD .. [[,{"bef]] } },
    finish = "MAX_TOKENS",
  },
  { name = "stopped for safety", parts = { { text = [[{"suggestions":[]] .. GOOD } }, finish = "SAFETY" },
  { name = "ended without a finish reason", parts = { { text = answer(GOOD, STYLE) } } },
  {
    name = "thoughts before the answer",
    parts = { { text = "thinking {", thought = true }, { text = answer(GOOD) } },
    finish = "STOP",
  },
  {
    name = "usage reported with the answer",
    parts = { { text = answer(GOOD) } },
    finish = "STOP",
    usage = { promptTokenCount = 7, candidatesTokenCount = 42 },
  },
  {
    name = "prompt blocked",
    events = { [[{"promptFeedback":{"blockReason":"SAFETY"}}]] },
    body = [[{"promptFeedback":{"blockReason":"SAFETY"}}]],
  },
  { name = "no candidates", events = { "{}" }, body = "{}" },
  { name = "not JSON at all", events = { "<html>" }, body = "<html>" },
}

local function chars(text, size)
  local pieces = {}
  for i = 0, vim.fn.strchars(text) - 1, size do
    pieces[#pieces + 1] = vim.fn.strcharpart(text, i, size)
  end
  return pieces
end

---The events Gemini streams for a case: one per part, or one per `size` characters of each.
local function events(case, size)
  if case.events then
    return case.events
  end
  local parts = {}
  for _, p in ipairs(case.parts) do
    for _, piece in ipairs(size and chars(p.text, size) or { p.text }) do
      parts[#parts + 1] = { text = piece, thought = p.thought }
    end
  end
  local out = {}
  for i, p in ipairs(parts) do
    local last = i == #parts
    out[i] = vim.json.encode({
      candidates = { { content = { parts = { p } }, finishReason = last and case.finish or nil } },
      usageMetadata = last and case.usage or nil,
    })
  end
  return out
end

---What the streaming client hands over for `payloads`, received `size` bytes at a time.
local function streamed(case, payloads, size)
  local bytes = table.concat(vim.tbl_map(function(p)
    return "data: " .. p .. "\n\n"
  end, payloads))
  http.stream = function(_, on_data, cb)
    for i = 1, #bytes, size or #bytes do
      on_data(bytes:sub(i, i + (size or #bytes) - 1))
    end
    cb({ status = 200, body = "" })
    return { cancel = function() end }
  end
  local got, done = {}, nil
  gemini.proofread_stream(TEXT, { split = case.numbered and SPLIT or nil }, function(sugs)
    vim.list_extend(got, sugs)
  end, function(err, usage, unreadable)
    done = { suggestions = got, err = err, usage = usage, unreadable = unreadable }
  end)
  return assert(done, "the stream did not end")
end

---What the one-shot client reads from the same answer in a single response.
local function whole(case)
  local body = case.body
    or vim.json.encode({
      candidates = { { content = { parts = case.parts }, finishReason = case.finish } },
      usageMetadata = case.usage,
    })
  local suggestions, err, usage = gemini.parse_response(body, case.numbered)
  return { suggestions = suggestions, err = err, usage = usage }
end

---As the recording holds it: JSON drops nil fields and keeps no distinction a reader cannot see.
local function as_recorded(v)
  return vim.json.decode(vim.json.encode(v))
end

describe("reading Gemini's answers", function()
  local orig_stream = http.stream
  local golden = RECORD and {} or vim.json.decode(table.concat(vim.fn.readfile(GOLDEN), "\n"))
  before_each(function()
    config.setup({ api_key = "test-key" })
  end)
  after_each(function()
    http.stream = orig_stream
  end)

  for _, case in ipairs(CASES) do
    it("takes the recorded fixes from: " .. case.name, function()
      local got = as_recorded({ stream = streamed(case, events(case)), whole = whole(case) })
      -- However the answer is cut into events and the events into bytes, the fixes are the same.
      for _, cut in ipairs({ { bytes = 5 }, { chars = 17 }, { chars = 17, bytes = 5 }, { chars = 1, bytes = 1 } }) do
        local again = streamed(case, events(case, cut.chars), cut.bytes)
        assert.same(got.stream, as_recorded(again), vim.inspect(cut))
      end
      if RECORD then
        golden[case.name] = got
      else
        assert.same(golden[case.name], got)
      end
    end)
  end

  it("has a recording for every answer and no other", function()
    if RECORD then
      local lines = { "{" }
      for i, case in ipairs(CASES) do
        local entry = ("  %s: %s"):format(vim.json.encode(case.name), vim.json.encode(golden[case.name]))
        lines[#lines + 1] = entry .. (i < #CASES and "," or "")
      end
      lines[#lines + 1] = "}"
      vim.fn.writefile(lines, GOLDEN)
    end
    local names = vim.tbl_map(function(case)
      return case.name
    end, CASES)
    table.sort(names)
    local recorded = vim.tbl_keys(vim.json.decode(table.concat(vim.fn.readfile(GOLDEN), "\n")))
    table.sort(recorded)
    assert.same(names, recorded)
  end)
end)
