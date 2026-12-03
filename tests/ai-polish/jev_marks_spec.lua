local marks = require("ai-polish.jev_marks")
local http = require("ai-polish.http")
local units = require("ai-polish.units")

-- Stands in for BudouX: every sentence is cut into the given chunks, or kept whole.
local function split(text, chunks)
  return units.split(text, {
    parse = function(sentence)
      return chunks and chunks[sentence] or { sentence }
    end,
  })
end

local function shown(body, key)
  return body.questions[key].instructions.sentence
end

describe("jev_marks", function()
  describe("bodies", function()
    it("asks 40 bunsetsu per request, in text order, keyed by measure and number", function()
      local text = string.rep("あい。", 41)
      local bodies = marks.bodies(text, split(text))
      assert.equals(2, #bodies)
      assert.equals(40, vim.tbl_count(bodies[1].questions))
      assert.is_not_nil(bodies[1].questions.e0001)
      assert.is_not_nil(bodies[1].questions.e0040)
      assert.same({ "e0041" }, vim.tbl_keys(bodies[2].questions))
      assert.equals("あい。", bodies[2].state)
      assert.equals("jev-latest", bodies[1].model)
    end)

    it("brackets the asked bunsetsu and shows up to 12 on each side within its sentence", function()
      local chunks = {}
      for i = 1, 30 do
        chunks[i] = ("%02d"):format(i)
      end
      local sentence = table.concat(chunks) .. "。"
      chunks[30] = "30。"
      local text = "前の文。" .. sentence
      local body = marks.bodies(text, split(text, { [sentence] = chunks }))[1]
      -- Unit 1 is the sentence before; the long sentence's 15th unit is number 16.
      assert.equals(
        table.concat(chunks, "", 3, 14) .. "【15】" .. table.concat(chunks, "", 16, 27),
        shown(body, "e0016")
      )
      assert.equals("【01】" .. table.concat(chunks, "", 2, 13), shown(body, "e0002"))
      assert.equals(table.concat(chunks, "", 18, 29) .. "【30。】", shown(body, "e0031"))
    end)

    it("asks with the errors measure and adds the spelling reference for repeated kana", function()
      local text = "それはよよよよい。"
      local q = marks.bodies(text, split(text))[1].questions.e0001
      assert.equals("noul", q.type)
      assert.truthy(q.instructions.question:find("書き手の文体", 1, true))
      assert.is_table(q.instructions.spelling_reference)
    end)
  end)

  describe("picks", function()
    it("keeps the bunsetsu at or above the threshold as byte ranges, in text order", function()
      local text = "今日は天気が良い。"
      local s = split(text, { [text] = { "今日は", "天気が", "良い。" } })
      local picked = marks.picks(s, {
        e0003 = { type = "noul", noul = 0.9 },
        e0001 = { type = "noul", noul = 0.55 },
        e0002 = { type = "noul", noul = 0.54 },
        b0002 = { type = "noul", noul = 0.99 },
      }, 0.55)
      assert.same({ { from = 0, to = #"今日は" }, { from = #"今日は天気が", to = #text } }, picked)
    end)
  end)

  describe("ask", function()
    local orig_post = http.post
    local posted

    before_each(function()
      posted = {}
      http.post = function(req, cb)
        local entry = { req = req, cb = cb, body = vim.json.decode(req.body) }
        posted[#posted + 1] = entry
        return {
          cancel = function()
            entry.cancelled = true
          end,
        }
      end
    end)

    after_each(function()
      http.post = orig_post
    end)

    local function answer(i, values)
      local answers = {}
      for k in pairs(posted[i].body.questions) do
        answers[k] = { type = "noul", noul = values[k] or 0 }
      end
      posted[i].cb({ status = 200, body = vim.json.encode({ answers = answers }) })
    end

    it("keeps a bounded number of requests in flight and hands over each request's marks", function()
      local text = string.rep("あい。", 120)
      local found, total = {}, nil
      marks.ask(text, "key", { in_flight = 2, max_requests = 20, threshold = 0.55 }, function(m)
        found[#found + 1] = m
      end, function(n)
        total = n.errors
      end)
      assert.equals(2, #posted)
      assert.equals("Bearer key", posted[1].req.headers.Authorization)
      answer(2, { e0041 = 0.9 })
      assert.equals(3, #posted)
      assert.same({ { { from = 360, to = 369 } } }, found)
      answer(1, {})
      answer(3, { e0081 = 0.7, e0082 = 0.7 })
      assert.equals(#found, 2)
      assert.equals(3, total)
    end)

    it("stops at max_requests, so a long text is only marked from its start", function()
      local text = string.rep("あい。", 120)
      marks.ask(text, "key", { in_flight = 16, max_requests = 2, threshold = 0.55 }, function() end, function() end)
      assert.equals(2, #posted)
    end)

    it("loses only a failed request's marks and retries once when Jev is busy", function()
      local text = string.rep("あい。", 80)
      local total
      marks.ask(
        text,
        "key",
        { in_flight = 2, max_requests = 20, threshold = 0.55, retry_ms = 0 },
        function() end,
        function(n)
          total = n.errors
        end
      )
      posted[1].cb({ status = 500, body = "" })
      posted[2].cb({ status = 429, body = "" })
      vim.wait(100, function()
        return #posted == 3
      end)
      answer(3, { e0041 = 0.9 })
      assert.equals(1, total)
    end)

    -- Issue #16: the written-style marks shown with S come from the second measure.
    it("asks the written measure alongside, in text order and within its own budget", function()
      local text = string.rep("あい。", 120)
      local opts = { in_flight = 16, max_requests = 2, threshold = 0.55, measures = { "errors", "written" } }
      local found, totals = {}, nil
      marks.ask(text, "key", opts, function(m, measure)
        found[#found + 1] = { measure, m }
      end, function(t)
        totals = t
      end)
      assert.same(
        { "e0001", "b0001", "e0041", "b0041" },
        vim.tbl_map(function(p)
          local keys = vim.tbl_keys(p.body.questions)
          table.sort(keys)
          return keys[1]
        end, posted)
      )
      answer(2, { b0002 = 0.9 })
      answer(1, { e0003 = 0.9 })
      answer(3, {})
      answer(4, { b0041 = 0.9, b0042 = 0.9 })
      assert.same({
        { "written", { { from = 9, to = 18 } } },
        { "errors", { { from = 18, to = 27 } } },
        { "written", { { from = 360, to = 369 }, { from = 369, to = 378 } } },
      }, found)
      assert.same({ errors = 1, written = 3 }, totals)
    end)

    it("cancels requests in flight and reports nothing afterwards", function()
      local text = string.rep("あい。", 80)
      local called = false
      local job = marks.ask(text, "key", { in_flight = 2, max_requests = 20, threshold = 0.55 }, function()
        called = true
      end, function()
        called = true
      end)
      job.cancel()
      assert.is_true(posted[1].cancelled and posted[2].cancelled)
      answer(1, { e0001 = 0.9 })
      assert.is_false(called)
    end)

    it("sends each request to Jev with the key, as the bodies built for the text", function()
      local text = string.rep("あい。", 80)
      marks.ask(text, "key", { in_flight = 16, max_requests = 20, threshold = 0.55 }, function() end, function() end)
      local bodies = marks.bodies(text, units.split(text), "errors")
      assert.equals(2, #posted)
      for i, p in ipairs(posted) do
        assert.equals(marks.endpoint, p.req.url)
        assert.same({ Authorization = "Bearer key", ["Content-Type"] = "application/json" }, p.req.headers)
        assert.equals(vim.json.encode(bodies[i]), p.req.body)
        assert.equals(5000, p.req.timeout_ms)
      end
    end)

    it("gives up a request Jev is busy for twice, and ends once every request is answered", function()
      local text = string.rep("あい。", 80)
      local found, ended = 0, 0
      local opts = { in_flight = 2, max_requests = 20, threshold = 0.55, retry_ms = 0 }
      marks.ask(text, "key", opts, function()
        found = found + 1
      end, function()
        ended = ended + 1
      end)
      posted[1].cb({ status = 529, body = "" })
      vim.wait(100, function()
        return #posted == 3
      end)
      posted[3].cb({ status = 529, body = "" })
      assert.equals(3, #posted)
      assert.equals(0, ended)
      answer(2, { e0041 = 0.9 })
      assert.same({ 1, 1 }, { found, ended })
      -- Nothing is reported after the end, whatever still comes in.
      answer(2, { e0041 = 0.9 })
      assert.same({ 1, 1 }, { found, ended })
    end)

    it("ends at once for a text with nothing to ask about", function()
      local totals
      marks.ask("", "key", { in_flight = 2, max_requests = 20, threshold = 0.55 }, function() end, function(t)
        totals = t
      end)
      assert.same({ errors = 0 }, totals)
      assert.equals(0, #posted)
    end)
  end)

  describe("every (for the level)", function()
    local orig_post = http.post
    local posted

    before_each(function()
      posted = {}
      http.post = function(req, cb)
        local entry = { req = req, cb = cb, body = vim.json.decode(req.body) }
        posted[#posted + 1] = entry
        return {
          cancel = function()
            entry.cancelled = true
          end,
        }
      end
    end)

    after_each(function()
      http.post = orig_post
    end)

    local function answer(i, values)
      local answers = {}
      for k in pairs(posted[i].body.questions) do
        answers[k] = { type = "noul", noul = values[k] or 0 }
      end
      posted[i].cb({ status = 200, body = vim.json.encode({ answers = answers }) })
    end

    it("asks the written measure with its own keys and question", function()
      local text = "それは良い。"
      local q = marks.bodies(text, split(text), "written")[1].questions.b0001
      assert.truthy(q.instructions.question:find("書き言葉に校正する", 1, true))
    end)

    it("collects every mark at Kotobae's level cut, in text order", function()
      local text = string.rep("あい。", 80)
      local got
      marks.every(text, split(text), "key", "written", function(m)
        got = m
      end)
      answer(2, { b0041 = 0.55 })
      answer(1, { b0001 = 0.9, b0002 = 0.54 })
      assert.same({ { from = 0, to = 9 }, { from = 360, to = 369 } }, got)
    end)

    it("fails the whole level when one request fails", function()
      local text = string.rep("あい。", 80)
      local got, err = "unset", nil
      marks.every(text, split(text), "key", "errors", function(m, e)
        got, err = m, e
      end)
      posted[1].cb({ status = 500, body = "" })
      assert.is_nil(got)
      assert.equals("service_error", err)
      assert.is_true(posted[2].cancelled)
    end)

    ---Ask for the level of 120 bunsetsu (three requests) and count the answers to the caller.
    local function level(opts)
      local text = string.rep("あい。", 120)
      local out = { n = 0 }
      out.job = marks.every(text, split(text), "key", "errors", function(m, e)
        out.marks, out.err, out.n = m, e, out.n + 1
      end, opts)
      return out, text
    end

    it("sends each request to Jev with the key, as the bodies built for the text", function()
      local _, text = level()
      local bodies = marks.bodies(text, split(text), "errors")
      assert.equals(3, #posted)
      for i, p in ipairs(posted) do
        assert.equals(marks.endpoint, p.req.url)
        assert.same({ Authorization = "Bearer key", ["Content-Type"] = "application/json" }, p.req.headers)
        assert.equals(vim.json.encode(bodies[i]), p.req.body)
        assert.equals(20000, p.req.timeout_ms)
      end
      posted = {}
      level({ timeout_ms = 500 })
      assert.equals(500, posted[1].req.timeout_ms)
    end)

    it("keeps a bounded number of requests in flight", function()
      local out = level({ in_flight = 2 })
      assert.equals(2, #posted)
      answer(1, {})
      assert.equals(3, #posted)
      answer(3, { e0081 = 0.9 })
      assert.equals(0, out.n)
      answer(2, { e0041 = 0.9 })
      assert.equals(1, out.n)
      assert.same({ { from = 360, to = 369 }, { from = 720, to = 729 } }, out.marks)
    end)

    it("asks once more when Jev is busy, and fails as busy the second time", function()
      for _, status in ipairs({ 429, 529 }) do
        posted = {}
        local out = level({ retry_ms = 0 })
        posted[2].cb({ status = status, body = "" })
        vim.wait(100, function()
          return #posted == 4
        end)
        assert.equals(posted[2].req.body, posted[4].req.body)
        assert.equals(0, out.n)
        posted[4].cb({ status = status, body = "" })
        assert.same({ 1, "busy" }, { out.n, out.err })
        assert.is_true(posted[1].cancelled and posted[3].cancelled)
        -- A failed level reports once, whatever still comes in.
        answer(1, {})
        assert.equals(1, out.n)
      end
    end)

    it("names why a request failed", function()
      for code, res in pairs({
        bad_key = { status = 401, body = "" },
        invalid_request = { status = 422, body = "" },
        service_error = { status = 503, body = "" },
        transport = { status = 0, body = "", err = "curl: (7) could not connect" },
        invalid_response = { status = 200, body = "<html>" },
      }) do
        posted = {}
        local out = level()
        posted[1].cb(res)
        assert.same({ 1, code }, { out.n, out.err }, code)
        assert.is_nil(out.marks)
      end
      posted = {}
      local out = level()
      posted[1].cb({ status = 403, body = "" })
      assert.equals("bad_key", out.err)
      posted = {}
      out = level()
      posted[1].cb({ status = 200, body = vim.json.encode({ answers = "none" }) })
      assert.equals("invalid_response", out.err)
    end)

    it("cancels requests in flight and reports nothing afterwards", function()
      local out = level()
      out.job.cancel()
      assert.is_true(posted[1].cancelled and posted[2].cancelled and posted[3].cancelled)
      answer(1, { e0001 = 0.9 })
      assert.equals(0, out.n)
    end)

    it("reports no marks, later, for a text with nothing to ask about", function()
      local got
      marks.every("", split(""), "key", "errors", function(m)
        got = m
      end)
      assert.is_nil(got)
      vim.wait(100, function()
        return got ~= nil
      end)
      assert.same({}, got)
      assert.equals(0, #posted)
    end)
  end)
end)
