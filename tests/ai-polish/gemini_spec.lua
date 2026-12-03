local gemini = require("ai-polish.gemini")
local http = require("ai-polish.http")
local config = require("ai-polish.config")
local prompt = require("ai-polish.prompt")

---The fields of a suggestion, in order, in the answer form the system prompt shows Gemini.
local function answer_fields(system)
  local example = assert(system:match('{"suggestions":%[{(.-)}%]}'), "the prompt shows no answer form")
  local fields = {}
  for field in example:gmatch('"([%w_]+)":') do
    fields[#fields + 1] = field
  end
  return fields
end

local function response(payload, extra)
  return vim.json.encode(vim.tbl_extend("force", {
    candidates = {
      { content = { parts = { { text = vim.json.encode(payload) } } }, finishReason = "STOP" },
    },
  }, extra or {}))
end

describe("gemini.parse_response", function()
  it("returns normalized suggestions", function()
    local function item(before, after, category)
      return {
        before = before,
        after = after,
        context_before = "",
        context_after = "",
        message = "m",
        category = category or "typo",
      }
    end
    local body = response({
      suggestions = {
        item("誤字", { "誤字", "正字", "正字" }),
        item("", { "x" }), -- empty before: dropped
        item("a", { "a" }), -- no-op: dropped
        item("b", { "c" }, "bogus"), -- not one of the categories: dropped
        item("d", { "e" }, "clarity"),
      },
    })
    local out, err = gemini.parse_response(body)
    assert.is_nil(err)
    assert.equals(2, #out)
    assert.same({ "正字" }, out[1].after) -- identity and duplicates removed
    assert.equals("clarity", out[2].category)
    assert.equals("suggestion", out[2].severity)
  end)

  it("reports blocked prompts", function()
    local out, err = gemini.parse_response(vim.json.encode({ promptFeedback = { blockReason = "SAFETY" } }))
    assert.is_nil(out)
    assert.matches("blocked.*SAFETY", err)
  end)

  it("reports safety stops and truncation", function()
    local _, err = gemini.parse_response(vim.json.encode({ candidates = { { finishReason = "SAFETY" } } }))
    assert.matches("SAFETY", err)
    local trunc = vim.json.encode({
      candidates = { { content = { parts = { { text = '{"suggestions":[{"bef' } } }, finishReason = "MAX_TOKENS" } },
    })
    local _, err2 = gemini.parse_response(trunc)
    assert.matches("truncated", err2)
  end)

  it("rejects malformed bodies", function()
    local _, err = gemini.parse_response("<html>")
    assert.matches("invalid JSON", err)
  end)
end)

describe("gemini.http_error", function()
  it("maps statuses and API messages", function()
    assert.is_nil(gemini.http_error({ status = 200, body = "" }))
    local err = gemini.http_error({ status = 403, body = vim.json.encode({ error = { message = "API key invalid" } }) })
    assert.matches("HTTP 403", err)
    assert.matches("API key invalid", err)
    assert.equals("request timed out", gemini.http_error({ status = 0, body = "", err = "request timed out" }))
  end)
end)

describe("gemini.proofread", function()
  local orig_post = http.post
  local orig_defer = vim.defer_fn
  before_each(function()
    config.setup({ api_key = "test-key" })
    vim.defer_fn = function(fn)
      fn()
      return { stop = function() end }
    end
  end)
  after_each(function()
    http.post = orig_post
    vim.defer_fn = orig_defer
  end)

  -- A response schema keeps Gemini 3.8 from answering for 10-20 s (issue #53); JSON mode stays.
  it("sends the key in a header and asks for JSON without a response schema", function()
    local seen
    http.post = function(req, cb)
      seen = req
      cb({ status = 200, body = response({ suggestions = {} }) })
      return { cancel = function() end }
    end
    local result
    gemini.proofread("text", { filetype = "markdown" }, function(s)
      result = s
    end)
    assert.same({}, result)
    assert.equals("test-key", seen.headers["x-goog-api-key"])
    assert.matches(":generateContent$", seen.url)
    assert.is_nil(seen.url:find("test-key", 1, true))
    local body = vim.json.decode(seen.body)
    assert.equals("application/json", body.generationConfig.responseMimeType)
    assert.is_nil(body.generationConfig.responseJsonSchema)
    assert.is_nil(body.generationConfig.responseSchema)
    assert.equals("low", body.generationConfig.thinkingConfig.thinkingLevel)
    assert.matches("markdown", body.systemInstruction.parts[1].text)
  end)

  it("retries 429/5xx and gives up after the retry budget", function()
    local calls = 0
    http.post = function(_, cb)
      calls = calls + 1
      cb({ status = 503, body = "" })
      return { cancel = function() end }
    end
    local err
    gemini.proofread("text", {}, function(_, e)
      err = e
    end)
    assert.equals(3, calls)
    assert.matches("HTTP 503", err)
  end)

  it("does not retry client errors", function()
    local calls = 0
    http.post = function(_, cb)
      calls = calls + 1
      cb({ status = 400, body = "" })
      return { cancel = function() end }
    end
    gemini.proofread("text", {}, function() end)
    assert.equals(1, calls)
  end)

  it("does not retry a timeout", function()
    local calls = 0
    http.post = function(_, cb)
      calls = calls + 1
      cb({ status = 0, body = "", err = "request timed out" })
      return { cancel = function() end }
    end
    local err
    gemini.proofread("text", {}, function(_, e)
      err = e
    end)
    assert.equals(1, calls)
    assert.equals("request timed out", err)
  end)

  it("sends the question to the model's endpoint with the configured timeout", function()
    local seen
    http.post = function(req, cb)
      seen = req
      cb({ status = 200, body = response({ suggestions = {} }) })
      return { cancel = function() end }
    end
    gemini.proofread("text", { filetype = "markdown" }, function() end)
    local opts = config.options
    assert.equals(("%s/models/%s:generateContent"):format(opts.endpoint, opts.model), seen.url)
    assert.same({ ["Content-Type"] = "application/json", ["x-goog-api-key"] = "test-key" }, seen.headers)
    assert.equals(vim.json.encode(gemini.build_body("text", { filetype = "markdown" })), seen.body)
    assert.equals(opts.timeout_ms, seen.timeout_ms)
  end)

  it("stops the request and a waiting retry when cancelled", function()
    local waiting, stopped, cancelled, calls, answered = nil, false, 0, 0, false
    vim.defer_fn = function(fn)
      waiting = fn
      return {
        stop = function()
          stopped = true
        end,
      }
    end
    http.post = function(_, cb)
      calls = calls + 1
      cb({ status = 503, body = "" })
      return {
        cancel = function()
          cancelled = cancelled + 1
        end,
      }
    end
    local handle = gemini.proofread("text", {}, function()
      answered = true
    end)
    handle.cancel()
    waiting()
    assert.same({ 1, 1, true, false }, { calls, cancelled, stopped, answered })
  end)

  it("fails fast without an API key", function()
    local env = vim.env.GEMINI_API_KEY
    local genv = vim.env.GOOGLE_API_KEY
    vim.env.GEMINI_API_KEY, vim.env.GOOGLE_API_KEY = nil, nil
    config.setup({})
    local err
    gemini.proofread("text", {}, function(_, e)
      err = e
    end)
    vim.wait(100, function()
      return err ~= nil
    end)
    vim.env.GEMINI_API_KEY, vim.env.GOOGLE_API_KEY = env, genv
    assert.matches("API key", err)
  end)
end)

describe("numbered requests (Japanese)", function()
  local units = require("ai-polish.units")
  local text = "訓練日程に確認した。"
  local split = units.split(text, {
    parse = function()
      return { "訓練日程に", "確認した。" }
    end,
  })

  it("sends the text with numbered units, numbering rules and an answer form without context", function()
    local body = gemini.build_body(text, { split = split })
    local user = body.contents[1].parts[1].text
    assert.truthy(user:find("〔1〕訓練日程に〔2〕確認した。", 1, true))
    local system = body.systemInstruction.parts[1].text
    assert.truthy(system:find("`from`", 1, true))
    assert.falsy(system:find("context_before", 1, true))
    assert.same({ "from", "to", "before", "after", "message", "category" }, answer_fields(system))
  end)

  it("keeps the context form for text that is not split", function()
    local body = gemini.build_body("teh text", {})
    assert.truthy(body.systemInstruction.parts[1].text:find("context_before", 1, true))
    assert.falsy(body.contents[1].parts[1].text:find("〔", 1, true))
  end)

  it("places each fix by its numbers and reports the ones it drops", function()
    local orig = http.post
    config.setup({ api_key = "k" })
    http.post = function(_, cb)
      cb({
        status = 200,
        body = response({
          suggestions = {
            {
              from = 1,
              to = 2,
              before = "日程に確認",
              after = { "日程を確認" },
              message = "m",
              category = "grammar",
              severity = "warning",
            },
            {
              from = 1,
              to = 1,
              before = "確認した",
              after = { "確認する" },
              message = "m",
              category = "grammar",
              severity = "warning",
            },
          },
        }),
      })
      return { cancel = function() end }
    end
    local got, dropped
    gemini.proofread(text, { split = split }, function(sugs, _, _, d)
      got, dropped = sugs, d
    end)
    http.post = orig
    assert.equals(1, #got)
    assert.equals(#"訓練", got[1].start)
    assert.equals(#"訓練日程に確認", got[1].finish)
    assert.equals(1, dropped)
  end)
end)

-- Gemini writes its answer in the order it is shown: with the explanation before the text to
-- fix, the answer let 正読 (for 精読) pass (#23). Without a response schema the system prompt is
-- the only place that order is told (#53).
describe("the answer form", function()
  local function system(language)
    local text = "目視による正読に移行したい。"
    local split = language == "ja"
        and require("ai-polish.units").split(text, {
          parse = function()
            return { "目視による", "正読に", "移行したい。" }
          end,
        })
      or nil
    return gemini.build_body(text, { split = split, language = language }).systemInstruction.parts[1].text
  end

  it("is shown to Gemini in order: the place, the text to fix, the fix, then why", function()
    assert.same({ "from", "to", "before", "after", "message", "category" }, answer_fields(system("ja")))
    assert.same(
      { "before", "after", "context_before", "context_after", "message", "category" },
      answer_fields(system("en"))
    )
  end)

  it("names the categories Gemini may answer with, written style for numbered Japanese only", function()
    for _, language in ipairs({ "ja", "en" }) do
      for _, category in ipairs(prompt.categories) do
        assert.truthy(system(language):find(('"%s"'):format(category), 1, true), language .. " " .. category)
      end
    end
    assert.truthy(system("ja"):find('"spoken"', 1, true))
    assert.falsy(system("en"):find("spoken", 1, true))
  end)

  -- Without the schema, correct texts drew preference fixes and a rewrite turned a "that is enough"
  -- into a request (#53 review). Kotobae's prompt shows the empty answer and kept them at 0; the
  -- answer form repeats what not to report.
  it("shows the empty answer and repeats what not to report", function()
    for _, language in ipairs({ "ja", "en" }) do
      local s = system(language)
      local form = s:sub((assert(s:find("Answer with one JSON object", 1, true))))
      assert.truthy(form:find('{"suggestions":[]}', 1, true), language)
      assert.truthy(form:find("equally correct", 1, true), language)
    end
    local form = system("ja"):sub((system("ja"):find("Answer with one JSON object", 1, true)))
    for _, rule in ipairs({ "話し言葉として正しい", "元の意味", "依頼" }) do
      assert.truthy(form:find(rule, 1, true), rule)
    end
  end)
end)

describe("gemini.proofread_stream", function()
  local orig_stream, orig_defer = http.stream, vim.defer_fn
  before_each(function()
    config.setup({ api_key = "test-key" })
    vim.defer_fn = function(fn)
      fn()
      return { stop = function() end }
    end
  end)
  after_each(function()
    http.stream, vim.defer_fn = orig_stream, orig_defer
  end)

  ---Stream `answer` as Gemini's whole text and collect what the client hands over.
  local function run(answer)
    http.stream = function(_, on_data, cb)
      local candidate = { content = { parts = { { text = answer } } }, finishReason = "STOP" }
      on_data("data: " .. vim.json.encode({ candidates = { candidate } }) .. "\n\n")
      cb({ status = 200, body = "" })
      return { cancel = function() end }
    end
    local got, done = {}, nil
    gemini.proofread_stream("teh text", {}, function(sugs)
      vim.list_extend(got, sugs)
    end, function(err, _, unreadable)
      done = { err = err, unreadable = unreadable }
    end)
    return got, assert(done, "the stream did not end")
  end

  local GOOD = [[{"before":"teh","after":["the"],"context_before":"","context_after":" text",]]
    .. [["message":"m","category":"typo"}]]

  it("drops each suggestion missing the text to fix or its fix, and counts them", function()
    local got, done = run(
      ([[{"suggestions":[%s,%s,%s,%s,%s]}]]):format(
        GOOD,
        [[{"after":["x"],"message":"m","category":"typo"}]],
        [[{"before":"text","message":"m","category":"typo"}]],
        [[{"before":"text","after":3,"message":"m","category":"typo"}]],
        [[{"before":7,"after":["x"],"message":"m","category":"typo"}]]
      )
    )
    assert.is_nil(done.err)
    assert.same(
      { "teh" },
      vim.tbl_map(function(s)
        return s.before
      end, got)
    )
    assert.equals(4, done.unreadable)
  end)

  -- What the response schema enforced before #53, now checked when the answer is read.
  it("keeps only suggestions the response schema would have allowed", function()
    local function with(changes)
      local s = vim.json.decode(GOOD)
      for k, v in pairs(changes) do
        s[k] = v ~= vim.NIL and v or nil
      end
      return vim.json.encode(s)
    end
    local bad = {
      with({ category = "misconversion" }), -- not one of the categories
      with({ category = "spoken" }), -- written style is asked of numbered Japanese only
      with({ category = vim.NIL }),
      with({ message = vim.NIL }),
      with({ context_before = vim.NIL }),
      with({ after = "the" }), -- a string, not an array
      with({ after = {} }),
    }
    local got, done = run(([[{"suggestions":[%s,%s]}]]):format(GOOD, table.concat(bad, ",")))
    assert.is_nil(done.err)
    assert.equals(1, #got)
    assert.equals(#bad, done.unreadable)
  end)

  it("keeps the first three candidates of a longer list", function()
    local got = run(([[{"suggestions":[%s]}]]):format(GOOD:gsub('%["the"%]', '["the","thee","then","them"]')))
    assert.same({ "the", "thee", "then" }, got[1].after)
  end)

  it("asks numbered requests for integer phrase numbers", function()
    local units = require("ai-polish.units")
    local text = "訓練日程に確認した。"
    local split = units.split(text, {
      parse = function()
        return { "訓練日程に", "確認した。" }
      end,
    })
    local function numbered(from)
      return ([[{"from":%s,"to":2,"before":"日程に確認","after":["日程を確認"],"message":"m","category":"grammar"}]]):format(
        from
      )
    end
    local spoken =
      [[{"from":2,"to":2,"before":"確認した","after":["確認いたした"],"message":"m","category":"spoken"}]]
    http.stream = function(_, on_data, cb)
      local answer = ([[{"suggestions":[%s,%s,%s,%s]}]]):format(numbered(1), numbered(1.5), numbered('"1"'), spoken)
      local candidate = { content = { parts = { { text = answer } } }, finishReason = "STOP" }
      on_data("data: " .. vim.json.encode({ candidates = { candidate } }) .. "\n\n")
      cb({ status = 200, body = "" })
      return { cancel = function() end }
    end
    local got, unreadable = {}, nil
    gemini.proofread_stream(text, { split = split, language = "ja" }, function(sugs)
      vim.list_extend(got, sugs)
    end, function(_, _, n)
      unreadable = n
    end)
    assert.same({ "grammar", "spoken" }, { got[1].category, got[2].category })
    assert.equals(2, unreadable)
  end)

  it("does not count a fix that changes nothing as unreadable", function()
    local same = GOOD:gsub('"teh"', '"the"')
    local _, done = run(([[{"suggestions":[%s,%s]}]]):format(GOOD, same))
    assert.equals(0, done.unreadable)
  end)

  it("fails an answer that is not in the asked form instead of finding no issues", function()
    local got, done = run("[" .. GOOD .. "]")
    assert.same({}, got)
    assert.matches("could not parse", done.err)
  end)

  ---Answer every request with `res`, after streaming `data` if given, and count the requests.
  local function respond(res, data)
    local calls = { n = 0, cancelled = 0 }
    http.stream = function(req, on_data, cb)
      calls.n, calls.req = calls.n + 1, req
      if data then
        on_data(data)
      end
      cb(res)
      return {
        cancel = function()
          calls.cancelled = calls.cancelled + 1
        end,
      }
    end
    return calls
  end

  ---@return table[] suggestions handed over, { err: string|nil, n: integer } how and how often it ended, table handle
  local function ask()
    local got, done = {}, { n = 0 }
    local handle = gemini.proofread_stream("teh text", { filetype = "markdown" }, function(sugs)
      vim.list_extend(got, sugs)
    end, function(err)
      done.err, done.n = err, done.n + 1
    end)
    return got, done, handle
  end

  local ANSWERED = "data: "
    .. vim.json.encode({
      candidates = {
        { content = { parts = { { text = ([[{"suggestions":[%s]}]]):format(GOOD) } } }, finishReason = "STOP" },
      },
    })
    .. "\n\n"

  it("asks the streaming endpoint the question the one-shot request asks", function()
    local calls = respond({ status = 200, body = "" }, ANSWERED)
    ask()
    local opts = config.options
    assert.equals(("%s/models/%s:streamGenerateContent?alt=sse"):format(opts.endpoint, opts.model), calls.req.url)
    assert.same({ ["Content-Type"] = "application/json", ["x-goog-api-key"] = "test-key" }, calls.req.headers)
    assert.equals(vim.json.encode(gemini.build_body("teh text", { filetype = "markdown" })), calls.req.body)
    assert.equals(opts.timeout_ms, calls.req.timeout_ms)
  end)

  it("retries 429/5xx and requests that never completed, waiting longer each time, then gives up", function()
    local delays = {}
    vim.defer_fn = function(fn, ms)
      delays[#delays + 1] = ms
      fn()
      return { stop = function() end }
    end
    for _, res in ipairs({
      { status = 503, body = "" },
      { status = 429, body = "" },
      { status = 0, body = "", err = "x" },
    }) do
      delays = {}
      local calls = respond(res)
      local got, done = ask()
      assert.equals(3, calls.n)
      assert.same({ 1000, 2000 }, delays)
      assert.same({}, got)
      assert.equals(1, done.n)
      assert.equals(gemini.http_error(res), done.err)
    end
  end)

  it("does not retry client errors or a timeout", function()
    for _, res in ipairs({ { status = 400, body = "" }, { status = 0, body = "", err = "request timed out" } }) do
      local calls = respond(res)
      local _, done = ask()
      assert.equals(1, calls.n)
      assert.equals(gemini.http_error(res), done.err)
    end
  end)

  it("does not ask again once a suggestion was handed over", function()
    local calls = respond({ status = 503, body = "" }, ANSWERED)
    local got, done = ask()
    assert.equals(1, calls.n)
    assert.equals(1, #got)
    assert.equals(1, done.n)
    assert.matches("HTTP 503", done.err)
  end)

  it("stops the request and a waiting retry when cancelled", function()
    local waiting, stopped
    vim.defer_fn = function(fn)
      waiting = fn
      return {
        stop = function()
          stopped = true
        end,
      }
    end
    local calls = respond({ status = 503, body = "" })
    local _, done, handle = ask()
    handle.cancel()
    waiting()
    assert.equals(1, calls.n)
    assert.equals(1, calls.cancelled)
    assert.is_true(stopped)
    assert.equals(0, done.n)
  end)
end)

describe("Japanese prompt rules", function()
  local function system(ctx)
    return gemini.build_body("text", ctx).systemInstruction.parts[1].text
  end

  it("adds Kotobae's rules for Japanese text", function()
    local s = system({ language = "ja" })
    for _, rule in ipairs({
      "固有名詞",
      "タオリ",
      "常体",
      "すすん",
      "なかったと思う",
      "よよよよ",
      "1行",
      -- What must be fixed every time (Kotobae #111)
      "誤変換",
      "えっと",
      "聞き違い",
      "常体と敬体の混在",
    }) do
      assert.truthy(s:find(rule, 1, true), rule)
    end
  end)

  -- Issue #16 (Kotobae #77): the writer's register stands; rewrites into written style come back
  -- as their own category, for any length, and quoted dialogue is left alone.
  it("asks for rewrites into written style as the spoken category, for Japanese only", function()
    local s = system({ language = "ja" })
    for _, rule in ipairs({
      "書き手の文体は、誤りではありません",
      '"spoken"',
      "文章の長さにかかわらず",
      "かぎかっこの中の会話文",
    }) do
      assert.truthy(s:find(rule, 1, true), rule)
    end
    assert.falsy(system({ language = "en" }):find("spoken", 1, true))
  end)

  it("leaves the prompt for other languages unchanged", function()
    for _, language in ipairs({ "en", "zh-Hans", "zh-Hant" }) do
      local s = system({ language = language })
      assert.falsy(s:find("常体", 1, true), language)
      assert.equals(system({}), s)
    end
  end)
end)

describe("severity from category", function()
  local function parsed(category, severity)
    return gemini.parse_response(response({
      suggestions = {
        {
          before = "a",
          after = { "b" },
          context_before = "",
          context_after = "",
          message = "m",
          category = category,
          severity = severity,
        },
      },
    }))[1].severity
  end

  it("marks errors as warnings and everything else as suggestions, whatever Gemini says", function()
    for _, c in ipairs({ "typo", "grammar", "punctuation" }) do
      assert.equals("warning", parsed(c, "info"), c)
    end
    for _, c in ipairs({ "style", "clarity", "consistency" }) do
      assert.equals("suggestion", parsed(c, "critical"), c)
    end
  end)

  it("keeps a rewrite into written style as spoken, a suggestion", function()
    local s = gemini.parse_response(
      response({
        suggestions = {
          { from = 1, to = 1, before = "a", after = { "b" }, message = "m", category = "spoken" },
        },
      }),
      true
    )[1]
    assert.equals("spoken", s.category)
    assert.equals("suggestion", s.severity)
  end)

  it("no longer asks Gemini for a severity", function()
    for _, ctx in ipairs({ {}, { language = "ja" } }) do
      assert.falsy(gemini.build_body("text", ctx).systemInstruction.parts[1].text:find("severity", 1, true))
    end
  end)
end)
