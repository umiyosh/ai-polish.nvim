-- End-to-end: command/API -> (stubbed) Gemini -> session + popup -> buffer edits.
local polish = require("ai-polish")
local http = require("ai-polish.http")
local popup = require("ai-polish.popup")
local session = require("ai-polish.session")

local function gemini_reply(suggestions)
  return {
    status = 200,
    body = vim.json.encode({
      candidates = {
        { content = { parts = { { text = vim.json.encode({ suggestions = suggestions }) } } }, finishReason = "STOP" },
      },
    }),
  }
end

local function sug(before, after, cb, ca)
  return {
    before = before,
    after = { after },
    context_before = cb or "",
    context_after = ca or "",
    message = "fix",
    category = "typo",
    severity = "warning",
  }
end

-- A fix in the numbered form Japanese requests use: `before` (found inside `near`) named by the
-- numbers of the units it lies in, whatever units BudouX made.
local function nsug(req, near, before, after)
  local text = vim.json.decode(req.body).contents[1].parts[1].text
  local starts, removed = {}, 0
  for pos, marker, num in text:gmatch("()(〔(%d+)〕)") do
    starts[#starts + 1] = { at = pos - removed, n = tonumber(num) }
    removed = removed + #marker
  end
  local plain = text:gsub("〔%d+〕", "")
  local at = assert(plain:find(near, 1, true), near) + assert(near:find(before, 1, true)) - 1
  local function unit_at(pos)
    local n
    for _, s in ipairs(starts) do
      if s.at <= pos then
        n = s.n
      end
    end
    return n
  end
  local s = sug(before, after)
  s.from, s.to, s.context_before, s.context_after = unit_at(at), unit_at(at + #before - 1), nil, nil
  return s
end

-- Every check opens the review, which has the focus; leave it before opening another buffer.
local function open_buffer(lines)
  popup.close()
  vim.cmd("enew!")
  local b = vim.api.nvim_get_current_buf()
  vim.bo[b].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  return b
end

local function lines(b)
  return vim.api.nvim_buf_get_lines(b, 0, -1, false)
end

describe("proofreading flow", function()
  local orig_post, orig_stream, orig_confirm, orig_notify = http.post, http.stream, polish._confirm, vim.notify
  local requests, reply, messages, jev_env

  before_each(function()
    jev_env, vim.env.TYPESAFE_API_KEY = vim.env.TYPESAFE_API_KEY, nil
    polish.setup({ api_key = "k" })
    requests, messages = {}, {}
    reply = function()
      return gemini_reply({})
    end
    http.post = function(req, cb)
      requests[#requests + 1] = req
      local res = reply(req)
      vim.schedule(function()
        cb(res)
      end)
      return { cancel = function() end }
    end
    -- Gemini streams: the whole answer comes as one server-sent event.
    http.stream = function(req, on_data, cb)
      requests[#requests + 1] = req
      local res = reply(req)
      vim.schedule(function()
        if res.status == 200 then
          on_data("data: " .. res.body .. "\n\n")
        end
        cb(res)
      end)
      return { cancel = function() end }
    end
    vim.notify = function(msg, level)
      messages[#messages + 1] = { msg = msg, level = level }
    end
  end)

  after_each(function()
    popup.close()
    http.post, http.stream, polish._confirm, vim.notify = orig_post, orig_stream, orig_confirm, orig_notify
    vim.env.TYPESAFE_API_KEY = jev_env
  end)

  local function wait_idle()
    vim.wait(1000, function()
      return polish.status() == "" or polish.status():match("^AI Polish: %d")
    end)
  end

  local function last_message()
    return messages[#messages] and messages[#messages].msg or ""
  end

  -- ERROR-level notifications are deferred with vim.schedule.
  local function wait_message(pattern)
    local found
    vim.wait(1000, function()
      for _, m in ipairs(messages) do
        if m.msg:match(pattern) then
          found = m
          return true
        end
      end
      return false
    end)
    return found or { msg = last_message() }
  end

  it("proofreads the buffer, opens the popup and applies accepted edits", function()
    local b = open_buffer({ "今日わ良い天気です。", "明日わ雨です。" })
    reply = function(req)
      return gemini_reply({ nsug(req, "今日わ", "わ", "は"), nsug(req, "明日わ", "わ", "は") })
    end
    vim.cmd("AiPolish")
    wait_idle()
    assert.equals(1, #requests)
    assert.is_true(popup.is_open())
    assert.equals("AI Polish: 2", polish.status(b))

    popup._actions.accept()
    assert.same({ "今日は良い天気です。", "明日わ雨です。" }, lines(b))
    popup._actions.reject()
    assert.same({ "今日は良い天気です。", "明日わ雨です。" }, lines(b))
    assert.is_false(popup.is_open())
    assert.is_nil(session.get(b))
  end)

  it("finds numbered fixes again when the buffer was edited while waiting", function()
    local b = open_buffer({ "今日わ良い天気です。" })
    reply = function(req)
      return gemini_reply({ nsug(req, "今日わ", "わ", "は") })
    end
    vim.cmd("AiPolish")
    -- Before the scheduled reply: the unit's offset in the sent text no longer holds.
    vim.api.nvim_buf_set_text(b, 0, 0, 0, 0, { "さて、" })
    wait_idle()
    popup._actions.accept()
    assert.same({ "さて、今日は良い天気です。" }, lines(b))
  end)

  it("sends the Japanese rules only with Japanese text", function()
    local function system_of(buffer_lines)
      requests = {}
      open_buffer(buffer_lines)
      vim.cmd("AiPolish")
      wait_idle()
      return vim.json.decode(requests[1].body).systemInstruction.parts[1].text
    end
    assert.truthy(system_of({ "今日わ良い天気です。" }):find("常体", 1, true))
    assert.falsy(system_of({ "teh weather is nice." }):find("常体", 1, true))
  end)

  it("proofreads only a charwise visual selection", function()
    local b = open_buffer({ "teh start, teh middle, teh end" })
    reply = function(req)
      local text = vim.json.decode(req.body).contents[1].parts[1].text
      assert.matches("TEXT\nteh middle\nTEXT", text)
      return gemini_reply({ sug("teh", "the", "", " middle") })
    end
    vim.api.nvim_win_set_cursor(0, { 1, 11 })
    vim.cmd("normal! v9l\27")
    vim.cmd("'<,'>AiPolish")
    wait_idle()
    popup._actions.accept()
    assert.same({ "teh start, the middle, teh end" }, lines(b))
  end)

  it("reports when there is nothing to fix", function()
    open_buffer({ "完璧な文章。" })
    vim.cmd("AiPolish")
    wait_idle()
    assert.is_true(popup.is_open())
    assert.matches("no issues found", last_message())
  end)

  -- Issue #53: without a response schema a suggestion can come back without its fix; it is left
  -- out of the review and the closing message says how many.
  it("reviews what it can read and counts the suggestions it could not", function()
    local b = open_buffer({ "今日わ良い天気です。明日わ雨です。" })
    reply = function(req)
      local broken = nsug(req, "明日わ", "わ", "は")
      broken.after = nil
      return gemini_reply({ nsug(req, "今日わ", "わ", "は"), broken })
    end
    vim.cmd("AiPolish")
    wait_idle()
    assert.equals("AI Polish: 1", polish.status(b))
    assert.truthy(last_message():find("1 suggestion(s) (1 unreadable ignored)", 1, true), last_message())
  end)

  it("says no issues were found and how many suggestions it could not read", function()
    open_buffer({ "完璧な文章。" })
    reply = function()
      return gemini_reply({ { before = "完璧", message = "m", category = "typo" } })
    end
    vim.cmd("AiPolish")
    wait_idle()
    assert.truthy(last_message():find("no issues found (1 unreadable ignored)", 1, true), last_message())
  end)

  -- Issue #16: the writer's register stands by default; rewrites into written style wait for S.
  describe("rewrites into written style", function()
    local function rewrite(req, near, before, after)
      local s = nsug(req, near, before, after)
      s.category = "spoken"
      return s
    end

    it("holds them back, counts them, and shows them with S", function()
      local b = open_buffer({ "今日わ天気がめっちゃ良いです。" })
      reply = function(req)
        return gemini_reply({
          nsug(req, "今日わ", "わ", "は"),
          rewrite(req, "めっちゃ", "めっちゃ", "とても"),
        })
      end
      vim.cmd("AiPolish")
      wait_idle()
      assert.equals("AI Polish: 1 (+1)", polish.status(b))
      assert.truthy(last_message():find("1 suggestion(s) · 1 written-style rewrite(s) held (S shows them)", 1, true))
      popup._actions.written()
      assert.equals("AI Polish: 2", polish.status(b))
      popup._actions.accept()
      popup._actions.accept()
      assert.same({ "今日は天気がとても良いです。" }, lines(b))
    end)

    it("says no issues were found but names what written style would add", function()
      local b = open_buffer({ "今日はめっちゃ良い天気です。" })
      reply = function(req)
        return gemini_reply({ rewrite(req, "めっちゃ", "めっちゃ", "とても") })
      end
      vim.cmd("AiPolish")
      wait_idle()
      assert.is_true(popup.is_open())
      assert.truthy(last_message():find("no issues found · 1 written-style rewrite(s) held", 1, true))
      vim.cmd("AiPolish review")
      assert.is_true(popup.is_open())
      popup._actions.written()
      popup._actions.accept()
      assert.same({ "今日はとても良い天気です。" }, lines(b))
    end)

    it("starts every new check with written style off", function()
      local b = open_buffer({ "今日わめっちゃ良い天気です。" })
      reply = function(req)
        return gemini_reply({
          nsug(req, "今日わ", "わ", "は"),
          rewrite(req, "めっちゃ", "めっちゃ", "とても"),
        })
      end
      vim.cmd("AiPolish")
      wait_idle()
      popup._actions.written()
      popup.close()
      vim.cmd("AiPolish")
      wait_idle()
      assert.equals("AI Polish: 1 (+1)", polish.status(b))
    end)
  end)

  -- Issue #51: every check the user starts opens the review, and S is always offered, as Kotobae.
  describe("the review after a check", function()
    local function rewrite(req, near, before, after)
      local s = nsug(req, near, before, after)
      s.category = "spoken"
      return s
    end

    local function popup_lines()
      return vim.api.nvim_buf_get_lines(popup.context().buf, 0, -1, false)
    end

    before_each(function()
      polish.setup({ api_key = "k", locale = "ja" })
    end)

    it("(a) opens with no issues and offers S when the check finds nothing", function()
      open_buffer({ "完璧な文章です。" })
      vim.cmd("AiPolish")
      wait_idle()
      assert.is_true(popup.is_open())
      local l = popup_lines()
      assert.truthy(l[1]:find("問題なし", 1, true), l[1])
      assert.falsy(l[1]:find("書き言葉", 1, true), l[1])
      assert.truthy(l[#l]:find("S written", 1, true), l[#l])
    end)

    it("(b) opens on rewrites alone and shows them with S", function()
      local b = open_buffer({ "今日はめっちゃ良い天気です。" })
      reply = function(req)
        return gemini_reply({ rewrite(req, "めっちゃ", "めっちゃ", "とても") })
      end
      vim.cmd("AiPolish")
      wait_idle()
      assert.is_true(popup.is_open())
      assert.truthy(
        popup_lines()[1]:find("問題なし · 書き言葉にするなら +1件", 1, true),
        popup_lines()[1]
      )
      assert.truthy(last_message():find("(S shows them)", 1, true), last_message())
      vim.cmd("normal S")
      assert.equals("めっちゃ", popup.context().session:current().before)
      popup._actions.accept()
      assert.same({ "今日はとても良い天気です。" }, lines(b))
    end)

    it("(c) says there is nothing to rewrite when S has nothing to show", function()
      open_buffer({ "完璧な文章です。" })
      vim.cmd("AiPolish")
      wait_idle()
      vim.cmd("normal S")
      assert.truthy(last_message():find("書き言葉にする所はありません", 1, true), last_message())
      assert.is_true(popup.is_open())
      assert.truthy(popup_lines()[1]:find("問題なし", 1, true))
      assert.falsy(popup_lines()[1]:find("書き言葉で表示中", 1, true))
    end)

    it("(d) reviews errors as before, with S offered whether or not rewrites are held", function()
      local b = open_buffer({ "今日わ天気がめっちゃ良いです。" })
      reply = function(req)
        return gemini_reply({
          nsug(req, "今日わ", "わ", "は"),
          rewrite(req, "めっちゃ", "めっちゃ", "とても"),
        })
      end
      vim.cmd("AiPolish")
      wait_idle()
      local l = popup_lines()
      assert.truthy(l[1]:find("^誤字 · 警告"), l[1])
      assert.truthy(l[1]:find("書き言葉にするなら +1件  1/1", 1, true), l[1])
      assert.truthy(l[#l]:find("S written", 1, true))
      popup._actions.accept()
      assert.truthy(popup_lines()[1]:find("書き言葉にするなら +1件", 1, true))
      popup.close()

      vim.api.nvim_buf_set_lines(b, 0, -1, false, { "今日わ良い天気です。" })
      reply = function(req)
        return gemini_reply({ nsug(req, "今日わ", "わ", "は") })
      end
      vim.cmd("AiPolish")
      wait_idle()
      l = popup_lines()
      assert.falsy(l[1]:find("書き言葉", 1, true), l[1])
      assert.truthy(l[#l]:find("S written", 1, true), l[#l])
      popup._actions.accept()
      assert.is_false(popup.is_open())
      assert.matches("review finished", last_message())
    end)

    it("does not open over a failed check", function()
      open_buffer({ "完璧な文章です。" })
      reply = function()
        return { status = 500, body = "boom" }
      end
      vim.cmd("AiPolish")
      wait_idle()
      vim.wait(100)
      assert.is_false(popup.is_open())
    end)
  end)

  -- Issue #46: Gemini sometimes folds a rewording of the next phrase into a typo fix.
  describe("a typo fix that also rewords another phrase", function()
    local TEXT = "一方で、耳読してから目視による正読に移行したいけど、"
      .. "それは有料で多分もう1冊電子書籍を買わないといけないから、そこだけもったいねーってなるね。"
    local FIXED = TEXT:gsub("正読", "精読")
    local MIXED = "正読に移行したいけど、"

    local function mixed(req)
      return nsug(req, MIXED, MIXED, "精読に移行したいけれど、")
    end

    local function spoken(req, near, before, after)
      local s = nsug(req, near, before, after)
      s.category = "spoken"
      return s
    end

    local function check(suggestions)
      local b = open_buffer({ TEXT })
      reply = function(req)
        return gemini_reply(suggestions(req))
      end
      vim.cmd("AiPolish")
      wait_idle()
      return b
    end

    it("lets the typo be accepted alone and leaves けど as written", function()
      local b = check(function(req)
        return { mixed(req) }
      end)
      assert.equals("AI Polish: 2", polish.status(b))
      assert.equals("正読に", popup.context().session:current().before)
      popup._actions.accept()
      assert.same({ FIXED }, lines(b))
      popup._actions.reject()
      assert.same({ FIXED }, lines(b))
      assert.is_false(popup.is_open())
    end)

    it("still applies the whole of Gemini's fix when both parts are accepted", function()
      local b = check(function(req)
        return { mixed(req) }
      end)
      popup._actions.accept_all()
      assert.same({ (FIXED:gsub("したいけど、", "したいけれど、")) }, lines(b))
    end)

    it("holds rewrites into written style back until S, as before", function()
      local b = check(function(req)
        return { mixed(req), spoken(req, "もったいねー", "もったいねー", "もったいない") }
      end)
      assert.equals("AI Polish: 2 (+1)", polish.status(b))
      popup._actions.written()
      assert.equals("AI Polish: 3", polish.status(b))
    end)

    it("adds nothing when the typo alone came first", function()
      local b = check(function(req)
        return { nsug(req, "正読に", "正読", "精読"), mixed(req) }
      end)
      assert.equals("AI Polish: 1", polish.status(b))
      popup._actions.accept()
      assert.same({ FIXED }, lines(b))
    end)

    it("keeps the typo alone that comes after it from showing twice", function()
      local b = check(function(req)
        return { mixed(req), nsug(req, "正読に", "正読", "精読") }
      end)
      assert.equals("AI Polish: 2", polish.status(b))
    end)

    it("keeps a grammar fix across phrases whole", function()
      local b = open_buffer({ "雨なので、寒いから家にいる。" })
      reply = function(req)
        local s = nsug(req, "なので、寒いから", "なので、寒いから", "で寒いので")
        s.category = "grammar"
        return gemini_reply({ s })
      end
      vim.cmd("AiPolish")
      wait_idle()
      assert.equals("AI Polish: 1", polish.status(b))
      popup._actions.accept()
      assert.same({ "雨で寒いので家にいる。" }, lines(b))
    end)

    ---One typo fix of `before` (found in `text`) with these candidates, in a buffer of `text`.
    local function typo_with(text, before, candidates)
      local b = open_buffer({ text })
      reply = function(req)
        local s = nsug(req, before, before, candidates[1])
        s.after = candidates
        return gemini_reply({ s })
      end
      vim.cmd("AiPolish")
      wait_idle()
      return b
    end

    describe("with candidates that change different phrases", function()
      local DATE = "日付は5月1日で、曜日は金曜日です。"
      local SPAN = "5月1日で、曜日は金曜日"
      local FIRST, SECOND = "5月1日で、曜日は木曜日", "5月2日で、曜日は金曜日"

      it("accepts all as Gemini's first candidate", function()
        local b = typo_with(DATE, SPAN, { FIRST, SECOND })
        popup._actions.accept_all()
        assert.same({ "日付は5月1日で、曜日は木曜日です。" }, lines(b))
      end)

      it("accepts each candidate as Gemini wrote it", function()
        local b = typo_with(DATE, SPAN, { FIRST, SECOND })
        popup._actions.accept(2)
        assert.same({ "日付は5月2日で、曜日は金曜日です。" }, lines(b))
        assert.is_false(popup.is_open())
      end)

      it("leaves the text as it was when rejected", function()
        local b = typo_with(DATE, SPAN, { FIRST, SECOND })
        popup._actions.reject()
        assert.same({ DATE }, lines(b))
        assert.is_false(popup.is_open())
      end)

      it("keeps けど when the first candidate fixes only the typo", function()
        local b =
          typo_with(TEXT, MIXED, { "精読に移行したいけど、", "精読に移行したいけれど、" })
        popup._actions.accept_all()
        assert.same({ FIXED }, lines(b))
      end)
    end)

    -- A typo fix over the whole sentence that changes only its ends, and a fix of the phrase left
    -- as it is between them, in one answer.
    describe("next to a fix of the phrase between its parts", function()
      local SENT = "正読の試料をみんなに配ったけど、"

      local function answer(order, more)
        local b = open_buffer({ SENT })
        reply = function(req)
          local ends = nsug(req, SENT, SENT, "精読の試料をみんなに配ったけれど、")
          local middle = nsug(req, "試料", "試料", "資料")
          local list = order == "ends first" and { ends, middle } or { middle, ends }
          return gemini_reply(vim.list_extend(list, more and more(req) or {}))
        end
        vim.cmd("AiPolish")
        wait_idle()
        return b
      end

      for _, order in ipairs({ "ends first", "middle first" }) do
        it("shows all three to accept at once, " .. order, function()
          local b = answer(order)
          assert.equals("AI Polish: 3", polish.status(b))
          popup._actions.accept_all()
          assert.same({ "精読の資料をみんなに配ったけれど、" }, lines(b))
        end)

        it("lets the two misconversions be accepted alone, " .. order, function()
          local b = answer(order)
          popup._actions.accept()
          popup._actions.accept()
          popup._actions.reject()
          assert.same({ "精読の資料をみんなに配ったけど、" }, lines(b))
          assert.is_false(popup.is_open())
        end)
      end

      it("still drops a fix that overlaps one of its parts", function()
        local b = answer("ends first", function(req)
          return { nsug(req, "正読の試料", "正読の試料", "精読の資料") }
        end)
        assert.equals("AI Polish: 3", polish.status(b))
        popup._actions.accept_all()
        assert.same({ "精読の資料をみんなに配ったけれど、" }, lines(b))
      end)

      it("leaves the rest of a fix it dropped free for a later fix", function()
        local b = open_buffer({ SENT })
        reply = function(req)
          return gemini_reply({
            nsug(req, "正読の試料", "正読の試料", "精読の資料"),
            nsug(req, SENT, SENT, "精読の試料をみんなに配ったけれど、"),
            nsug(req, "配ったけど", "配ったけど", "配ったけれど"),
          })
        end
        vim.cmd("AiPolish")
        wait_idle()
        popup._actions.accept_all()
        assert.same({ "精読の資料をみんなに配ったけれど、" }, lines(b))
      end)
    end)

    describe("that swaps two words", function()
      it("accepts the swap whole", function()
        local b = typo_with(
          "西から日が昇り、東に沈む。",
          "西から日が昇り、東",
          { "東から日が昇り、西" }
        )
        assert.equals("AI Polish: 1", polish.status(b))
        popup._actions.accept()
        assert.same({ "東から日が昇り、西に沈む。" }, lines(b))
      end)

      it("accepts a swap inside words whole", function()
        local text = "この商品は税込み1000円で、税抜き1100円です。"
        local b = typo_with(text, "税込み1000円で、税抜き", { "税抜き1000円で、税込み" })
        assert.equals("AI Polish: 1", polish.status(b))
        popup._actions.accept()
        assert.same({ "この商品は税抜き1000円で、税込み1100円です。" }, lines(b))
      end)
    end)

    describe("with candidates that share a phrase's part", function()
      local DATE = "日付は5月3日で、曜日は月曜日です。"
      local SPAN = "5月3日で、曜日は月曜日"
      local CANDIDATES =
        { "5月1日で、曜日は木曜日", "5月8日で、曜日は木曜日", "5月2日で、曜日は金曜日" }

      it("accepts each candidate as Gemini wrote it", function()
        for n, c in ipairs(CANDIDATES) do
          local b = typo_with(DATE, SPAN, CANDIDATES)
          assert.equals("AI Polish: 1", polish.status(b))
          popup._actions.accept(n)
          assert.same({ "日付は" .. c .. "です。" }, lines(b), n)
        end
      end)

      it("accepts all as Gemini's first candidate", function()
        local b = typo_with(DATE, SPAN, CANDIDATES)
        popup._actions.accept_all()
        assert.same({ "日付は" .. CANDIDATES[1] .. "です。" }, lines(b))
      end)
    end)

    -- 「（初級」 is closed by the ） already after it, which closes 「資料（」 instead.
    describe("that closes a bracket", function()
      local PAREN = "資料（正読の練習（初級）を配った。"
      local CLOSED = "資料（精読の練習（初級））を配った。"

      local function bracket()
        return typo_with(PAREN, "正読の練習（初級", { "精読の練習（初級）" })
      end

      it("closes it with accept all", function()
        local b = bracket()
        assert.equals("AI Polish: 2", polish.status(b))
        popup._actions.accept_all()
        assert.same({ CLOSED }, lines(b))
      end)

      it("closes it when each part is accepted", function()
        local b = bracket()
        popup._actions.accept()
        popup._actions.accept()
        assert.same({ CLOSED }, lines(b))
      end)

      it("fixes the typo alone when the bracket is rejected", function()
        local b = bracket()
        popup._actions.accept()
        popup._actions.reject()
        assert.same({ "資料（精読の練習（初級）を配った。" }, lines(b))
      end)

      it("closes it from a fix of the bracket alone", function()
        local b = typo_with(PAREN, "（初級", { "（初級）" })
        popup._actions.accept()
        assert.same({ "資料（正読の練習（初級））を配った。" }, lines(b))
      end)

      it("does not close it twice once the user closed it while the fix waits", function()
        local b = bracket()
        local at = #"資料（正読の練習（初級）"
        vim.api.nvim_buf_set_text(b, 0, at, 0, at, { "）" })
        popup._actions.accept_all()
        assert.same({ CLOSED }, lines(b))
      end)
    end)
  end)

  it("surfaces API errors", function()
    open_buffer({ "text" })
    reply = function()
      return { status = 401, body = "" }
    end
    vim.cmd("AiPolish")
    wait_idle()
    local m = wait_message("HTTP 401")
    assert.matches("HTTP 401", m.msg)
    assert.equals(vim.log.levels.ERROR, m.level)
  end)

  it("asks before sending large text and sends nothing when declined", function()
    polish.setup({ api_key = "k", guard = { confirm_chars = 100 } })
    open_buffer({ string.rep("長い文章。", 50) })
    local asked
    polish._confirm = function(msg)
      asked = msg
      return false
    end
    vim.cmd("AiPolish")
    assert.matches("chars", asked)
    assert.matches("cost", asked)
    assert.equals(0, #requests)
    assert.matches("cancelled", last_message())
  end)

  it("splits large text into chunks after confirmation", function()
    polish.setup({ api_key = "k", chunk = { max_chars = 500 }, guard = { confirm_chars = 100 } })
    local para = string.rep("あ", 400)
    local b = open_buffer({ para, "", para, "", "最後わ誤字。" })
    polish._confirm = function()
      return true
    end
    reply = function(req)
      local text = vim.json.decode(req.body).contents[1].parts[1].text
      if text:find("最後わ", 1, true) then
        return gemini_reply({ nsug(req, "最後わ", "わ", "は") })
      end
      return gemini_reply({})
    end
    vim.cmd("AiPolish")
    wait_idle()
    assert.is_true(#requests >= 2)
    popup._actions.accept()
    assert.equals("最後は誤字。", lines(b)[5])
  end)

  it("counts what lay beside a fix across the edge of a chunk", function()
    polish.setup({ api_key = "k", chunk = { max_chars = 500 }, guard = { confirm_chars = 100 } })
    polish._confirm = function()
      return true
    end
    local head = string.rep("あ", 498) .. "、"
    for _, typed in ipairs({ false, true }) do
      local b = open_buffer({ head .. "初級を配った。" })
      reply = function(req)
        local text = vim.json.decode(req.body).contents[1].parts[1].text
        if not text:find("初級", 1, true) then
          return gemini_reply({})
        end
        assert.falsy(text:find("、", 1, true))
        if typed then
          vim.api.nvim_buf_set_text(b, 0, #head, 0, #head, { "、" })
        end
        return gemini_reply({ nsug(req, "初級を", "初級", "、初級") })
      end
      vim.cmd("AiPolish")
      wait_idle()
      popup._actions.accept_all()
      assert.same({ head .. "、初級を配った。" }, lines(b), typed)
    end
  end)

  it("refuses text beyond guard.max_chars", function()
    polish.setup({ api_key = "k", guard = { max_chars = 10 } })
    open_buffer({ string.rep("x", 50) })
    vim.cmd("AiPolish")
    assert.equals(0, #requests)
    assert.matches("too large", wait_message("too large").msg)
  end)

  -- lazy.nvim loads the plugin on the first :AiPolish and runs it through vim.cmd();
  -- an ERROR notification must not turn into an exception there.
  it("does not raise when invoked through vim.cmd without an API key", function()
    local gemini_env, google_env = vim.env.GEMINI_API_KEY, vim.env.GOOGLE_API_KEY
    vim.env.GEMINI_API_KEY, vim.env.GOOGLE_API_KEY = nil, nil
    polish.setup({})
    open_buffer({ "text" })
    vim.notify = orig_notify -- the real one is what turns ERROR into an exception
    local ok, err = pcall(vim.cmd, "AiPolish")
    vim.env.GEMINI_API_KEY, vim.env.GOOGLE_API_KEY = gemini_env, google_env
    assert.is_true(ok, err)
    assert.equals(0, #requests)
  end)

  it("cancels an in-flight request", function()
    open_buffer({ "text" })
    local cancelled = false
    http.stream = function()
      return {
        cancel = function()
          cancelled = true
        end,
      }
    end
    vim.cmd("AiPolish")
    assert.equals("AI Polish…", polish.status())
    vim.cmd("AiPolish cancel")
    assert.is_true(cancelled)
    assert.equals("", polish.status())
  end)

  describe("with Jev's tentative marks", function()
    local tentative = require("ai-polish.tentative")
    local pending

    before_each(function()
      vim.env.TYPESAFE_API_KEY = "jev-key"
      polish.setup({ api_key = "k", evaluation = { auto_max_chars = 0 } })
      pending = {}
      http.post = function(req, cb)
        requests[#requests + 1] = req
        pending[#pending + 1] = { req = req, cb = cb, jev = req.url:find("typesafe", 1, true) ~= nil }
        return { cancel = function() end }
      end
      http.stream = function(req, on_data, cb)
        requests[#requests + 1] = req
        pending[#pending + 1] = { req = req, cb = cb, on_data = on_data, jev = false }
        return { cancel = function() end }
      end
    end)

    local function marked(b)
      return #vim.api.nvim_buf_get_extmarks(b, tentative.ns, 0, -1, {})
    end

    local function answer(jev, res)
      for _, p in ipairs(pending) do
        if p.jev == jev then
          local r = res(p)
          if p.on_data then
            p.on_data("data: " .. r.body .. "\n\n")
          end
          p.cb(r)
        end
      end
    end

    local function answer_jev()
      answer(true, function(p)
        local answers = {}
        for k in pairs(vim.json.decode(p.req.body).questions) do
          answers[k] = { type = "noul", noul = 0.9 }
        end
        return { status = 200, body = vim.json.encode({ answers = answers }) }
      end)
    end

    it("asks Jev alongside Gemini and underlines its marks until Gemini's fixes arrive", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      assert.equals(3, #pending)
      answer_jev()
      assert.is_true(marked(b) > 0)
      answer(false, function(p)
        return gemini_reply({ nsug(p.req, "今日わ", "わ", "は") })
      end)
      wait_idle()
      assert.equals(0, marked(b))
      assert.equals("AI Polish: 1", polish.status(b))
    end)

    -- Issue #16: the written-style marks take the place of the error marks while written style
    -- is on.
    it("asks for written-style marks too and underlines them instead while written style is on", function()
      local b = open_buffer({ "今日わめっちゃ良い天気です。" })
      vim.cmd("AiPolish")
      answer(true, function(p)
        local answers = {}
        for k in pairs(vim.json.decode(p.req.body).questions) do
          answers[k] = { type = "noul", noul = k:match("^b") and 0.9 or 0 }
        end
        return { status = 200, body = vim.json.encode({ answers = answers }) }
      end)
      assert.equals(0, marked(b))
      -- Gemini's first fix, at the start of the text, while it is still writing.
      local g = vim.iter(pending):find(function(p)
        return not p.jev
      end)
      local text = '{"suggestions":[' .. vim.json.encode(nsug(g.req, "今日わ", "わ", "は"))
      local candidate = { content = { parts = { { text = text } } } }
      g.on_data("data: " .. vim.json.encode({ candidates = { candidate } }) .. "\n\n")
      assert.is_true(popup.is_open())
      assert.equals(0, marked(b))
      popup._actions.written()
      assert.is_true(marked(b) > 0)
      popup._actions.written()
      assert.equals(0, marked(b))
      vim.cmd("AiPolish cancel")
    end)

    it("clears the marks when the check is cancelled", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      answer_jev()
      assert.is_true(marked(b) > 0)
      vim.cmd("AiPolish cancel")
      assert.equals(0, marked(b))
    end)

    it("does not ask Jev about text that is not Japanese, or when marks are disabled", function()
      open_buffer({ "teh start" })
      vim.cmd("AiPolish")
      assert.equals(1, #pending)
      vim.cmd("AiPolish cancel")
      polish.setup({ api_key = "k", evaluation = { auto_max_chars = 0, marks = { enabled = false } } })
      open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      assert.equals(2, #pending)
      vim.cmd("AiPolish cancel")
    end)

    -- Requests for the underlines; the level's mark requests (20 s timeout) are not underlines.
    local function mark_requests()
      return vim.tbl_filter(function(p)
        return p.jev and p.req.timeout_ms == 5000 and vim.json.decode(p.req.body).questions.e0001 ~= nil
      end, pending)
    end

    it("underlines marks on an explicit evaluation and keeps them until cleared", function()
      local eval = require("ai-polish.evaluation")
      local b = open_buffer({ "今日わ良い天気です。" })
      eval.evaluate({ bufnr = b, whole = true })
      assert.equals(1, #mark_requests())
      local p = mark_requests()[1]
      p.cb({ status = 200, body = vim.json.encode({ answers = { e0001 = { type = "noul", noul = 0.9 } } }) })
      assert.equals(1, marked(b))
      vim.cmd("AiPolish clear")
      assert.equals(0, marked(b))
    end)

    it("does not underline marks on an automatic evaluation", function()
      polish.setup({ api_key = "k" })
      local b = open_buffer({ "今日わ良い天気です。" })
      require("ai-polish.evaluation").evaluate({ bufnr = b, whole = true, automatic = true })
      assert.is_true(#pending > 0)
      assert.equals(0, #mark_requests())
      vim.cmd("AiPolish clear")
    end)
  end)

  describe("while Gemini streams", function()
    local stream

    before_each(function()
      stream = nil
      http.stream = function(req, on_data, cb)
        requests[#requests + 1] = req
        stream = { on_data = on_data, cb = cb }
        return { cancel = function() end }
      end
    end)

    -- Sends the next piece of the answer text as one server-sent event.
    local function send(piece, finish)
      local candidate = { content = { parts = { { text = piece } } }, finishReason = finish }
      stream.on_data("data: " .. vim.json.encode({ candidates = { candidate } }) .. "\n\n")
    end

    local function suggestion(before, after, cb, ca)
      return vim.json.encode(sug(before, after, cb, ca))
    end

    local function header()
      return vim.api.nvim_buf_get_lines(popup.context().buf, 0, 1, false)[1]
    end

    it("opens the review on the first suggestion and adds later ones as they come", function()
      local b = open_buffer({ "teh cat adn dog" })
      vim.cmd("AiPolish")
      send('{"suggestions":[' .. suggestion("teh", "the", "", " cat"))
      assert.is_true(popup.is_open())
      assert.truthy(header():find("1/1…", 1, true))
      send(", " .. suggestion("adn", "and", "cat ", " dog"))
      assert.truthy(header():find("1/2…", 1, true))
      popup._actions.accept()
      assert.same({ "the cat adn dog" }, lines(b))
      send("]}", "STOP")
      stream.cb({ status = 200, body = "" })
      assert.truthy(header():find("1/1$"))
      popup._actions.accept()
      assert.same({ "the cat and dog" }, lines(b))
    end)

    it("waits when every suggestion so far is handled and reopens on the next one", function()
      local b = open_buffer({ "teh cat adn dog" })
      vim.cmd("AiPolish")
      send('{"suggestions":[' .. suggestion("teh", "the", "", " cat"))
      popup._actions.reject()
      assert.is_false(popup.is_open())
      assert.falsy(last_message():find("review finished", 1, true))
      send(", " .. suggestion("adn", "and", "cat ", " dog"))
      assert.is_true(popup.is_open())
      popup._actions.accept()
      assert.same({ "teh cat and dog" }, lines(b))
    end)

    it("keeps the suggestions received when the stream stops partway", function()
      local b = open_buffer({ "teh cat adn dog" })
      vim.cmd("AiPolish")
      send('{"suggestions":[' .. suggestion("teh", "the", "", " cat"))
      stream.cb({ status = 0, body = "", err = "connection reset" })
      local msg = wait_message("stopped partway").msg
      assert.truthy(msg:find("showing the 1 suggestion(s) received): connection reset", 1, true), msg)
      assert.equals("AI Polish: 1", polish.status(b))
      popup._actions.accept()
      assert.same({ "the cat adn dog" }, lines(b))
    end)

    it("does not close a bracket twice once the user closed it before the fix came", function()
      for _, typed_at in ipairs({ #"資料（正読の練習（初級", #"資料（正読の練習（初級）" }) do
        local b = open_buffer({ "資料（正読の練習（初級）を配った。" })
        vim.cmd("AiPolish")
        vim.api.nvim_buf_set_text(b, 0, typed_at, 0, typed_at, { "）" })
        local s = nsug(
          requests[#requests],
          "正読の練習（初級",
          "正読の練習（初級",
          "精読の練習（初級）"
        )
        send('{"suggestions":[' .. vim.json.encode(s) .. "]}", "STOP")
        stream.cb({ status = 200, body = "" })
        popup._actions.accept_all()
        assert.same({ "資料（精読の練習（初級））を配った。" }, lines(b), typed_at)
      end
    end)

    describe("a typo fix of a sentence's ends and a fix of the phrase between them, one by one", function()
      local SENT = "正読の試料をみんなに配ったけど、"

      local function fixes()
        local req = requests[#requests]
        return vim.json.encode(nsug(req, SENT, SENT, "精読の試料をみんなに配ったけれど、")),
          vim.json.encode(nsug(req, "試料", "試料", "資料"))
      end

      for _, middle_first in ipairs({ false, true }) do
        it(("shows all three, the middle %s"):format(middle_first and "first" or "last"), function()
          local b = open_buffer({ SENT })
          vim.cmd("AiPolish")
          local ends, middle = fixes()
          local first, second = ends, middle
          if middle_first then
            first, second = middle, ends
          end
          send('{"suggestions":[' .. first)
          send(", " .. second .. "]}", "STOP")
          stream.cb({ status = 200, body = "" })
          assert.equals("AI Polish: 3", polish.status(b))
          popup._actions.accept_all()
          assert.same({ "精読の資料をみんなに配ったけれど、" }, lines(b))
        end)
      end

      it("places the ends after the middle was accepted", function()
        local b = open_buffer({ SENT })
        vim.cmd("AiPolish")
        local ends, middle = fixes()
        send('{"suggestions":[' .. middle)
        popup._actions.accept()
        assert.same({ "正読の資料をみんなに配ったけど、" }, lines(b))
        send(", " .. ends .. "]}", "STOP")
        stream.cb({ status = 200, body = "" })
        popup._actions.accept()
        popup._actions.reject()
        assert.same({ "精読の資料をみんなに配ったけど、" }, lines(b))
      end)

      it("places the middle after one end was accepted", function()
        local b = open_buffer({ SENT })
        vim.cmd("AiPolish")
        local ends, middle = fixes()
        send('{"suggestions":[' .. ends)
        popup._actions.accept()
        assert.same({ "精読の試料をみんなに配ったけど、" }, lines(b))
        send(", " .. middle .. "]}", "STOP")
        stream.cb({ status = 200, body = "" })
        popup._actions.accept_all()
        assert.same({ "精読の資料をみんなに配ったけれど、" }, lines(b))
      end)

      it("does not show again a part rejected before the same fix came again", function()
        local b = open_buffer({ SENT })
        vim.cmd("AiPolish")
        local ends = fixes()
        send('{"suggestions":[' .. ends)
        popup._actions.reject()
        send(", " .. ends .. "]}", "STOP")
        stream.cb({ status = 200, body = "" })
        popup._actions.accept_all()
        assert.same({ "正読の試料をみんなに配ったけれど、" }, lines(b))
      end)
    end)

    -- What the user typed while Gemini was writing is told from what was beside the fix in the
    -- text sent, found where Gemini's answer names it there (unit numbers, or the context).
    describe("after the user edited the text before the answer came", function()
      ---Check `text` (a charwise selection of `select` = { col, chars } if given), make each edit
      ---{ col, typed, replaced bytes or none } in turn, then answer with what `answer(req)` gives.
      local function answered(text, edits, answer, select)
        local b = open_buffer({ text })
        if select then
          vim.api.nvim_win_set_cursor(0, { 1, select[1] })
          vim.cmd(("normal! v%dl\27"):format(select[2] - 1))
          vim.cmd("'<,'>AiPolish")
        else
          vim.cmd("AiPolish")
        end
        for _, e in ipairs(edits) do
          vim.api.nvim_buf_set_text(b, 0, e[1], 0, e[1] + (e[3] or 0), vim.split(e[2], "\n", { plain = true }))
        end
        local sugs = vim.tbl_map(vim.json.encode, answer(requests[#requests]))
        send('{"suggestions":[' .. table.concat(sugs, ",") .. "]}", "STOP")
        stream.cb({ status = 200, body = "" })
        return b
      end

      local LESSON = "資料（練習（初級）を配った。"
      -- A short selection goes without unit numbers, so its fix comes with context instead.
      local function close(req)
        if vim.json.decode(req.body).contents[1].parts[1].text:find("〔", 1, true) then
          return { nsug(req, "初級", "初級", "初級）") }
        end
        return { sug("初級", "初級）", "練習（", "") }
      end

      it("does not close a bracket twice that the user closed after typing inside it", function()
        for _, accept in ipairs({ "accept", "accept_all" }) do
          local b =
            answered(LESSON, { { #"資料（練習（", "超" }, { #"資料（練習（超初級）", "）" } }, close)
          popup._actions[accept]()
          assert.same({ "資料（練習（超初級））を配った。" }, lines(b), accept)
        end
      end)

      it("closes it when the user only typed inside it, and undoes and redoes that", function()
        local b = answered(LESSON, { { #"資料（練習（", "超" } }, close)
        local s = popup.context().session
        assert.is_true(s:accept())
        assert.same({ "資料（練習（超初級））を配った。" }, lines(b))
        assert.is_true(s:undo())
        assert.same({ "資料（練習（超初級）を配った。" }, lines(b))
        assert.is_true(s:redo())
        assert.same({ "資料（練習（超初級））を配った。" }, lines(b))
      end)

      it("closes it only once with the selection ending before the bracket", function()
        for _, typed in ipairs({ {}, { { #"資料（練習（初級）", "）" } } }) do
          local b = answered(LESSON, typed, close, { #"資料（", 5 })
          popup._actions.accept_all()
          assert.same({ "資料（練習（初級））を配った。" }, lines(b), #typed)
        end
      end)

      local function going()
        return { sug("goin", "going", "We are ", " home.") }
      end

      it("does not add a letter the user already typed after adding words before the word", function()
        local b = answered("We are goin home.", { { #"We are ", "really " }, { #"We are really goin", "g" } }, going)
        popup._actions.accept_all()
        assert.same({ "We are really going home." }, lines(b))
      end)

      it("adds the letter when the user only added words before the word", function()
        local b = answered("We are goin home.", { { #"We are ", "really " } }, going)
        popup._actions.accept_all()
        assert.same({ "We are really going home." }, lines(b))
      end)

      local function first_goin()
        return { sug("goin", "going", "Start ", ", then going home.") }
      end

      it("tells the word Gemini meant from the same word fixed later in the line", function()
        for _, accept in ipairs({ "accept", "accept_all" }) do
          local typed = { { #"Start ", "originally " }, { #"Start originally goin", "g" } }
          local b = answered("Start goin, then going home.", typed, first_goin)
          popup._actions[accept]()
          assert.same({ "Start originally going, then going home." }, lines(b), accept)
        end
      end)

      it("fixes the word Gemini meant when the user only added words before it", function()
        local b = answered("Start goin, then going home.", { { #"Start ", "originally " } }, first_goin)
        popup._actions.accept_all()
        assert.same({ "Start originally going, then going home." }, lines(b))
      end)

      it("does not add what is already there to a fix not found in the text sent", function()
        local b = answered("We are home.", { { #"We are ", "going " } }, going)
        popup._actions.accept_all()
        assert.same({ "We are going home." }, lines(b))
      end)

      it("does not add twice what the user typed before a word", function()
        local b = answered("I am happy.", { { #"I am ", "very " } }, function()
          return { sug("happy", "very happy", "I am ", ".") }
        end)
        popup._actions.accept_all()
        assert.same({ "I am very happy." }, lines(b))
      end)

      -- A fix goes only where Gemini read its text, followed through the edits since. The same
      -- words elsewhere, or text Gemini could have meant in two places, get nothing.
      describe("never moves a fix to the same text elsewhere", function()
        local NO = "部品番号は"

        ---Each of a and A leaves `want` after the edits and the answer.
        local function each_accept(text, edits, answer, want)
          for _, accept in ipairs({ "accept", "accept_all" }) do
            local b = answered(text, edits, answer)
            if popup.is_open() then
              popup._actions[accept]()
            end
            assert.same(want, lines(b), accept)
          end
        end

        it("leaves a number the user rewrote while the fix was on its way", function()
          local edits = { { #(NO .. "A"), "2", 1 }, { #(NO .. "A200B10"), "0" } }
          each_accept(NO .. "A100B10です。", edits, function(req)
            return { nsug(req, "A100B10", "10", "100") }
          end, { NO .. "A200B100です。" })
        end)

        it("does not follow its text to where the user typed it anew", function()
          local edits = { { #(NO .. "A"), "2", 1 }, { #(NO .. "A200B"), "1", 1 }, { #(NO .. "A200B10"), "0" } }
          each_accept(NO .. "A100B20です。", edits, function(req)
            return { nsug(req, "A100B20", "10", "100") }
          end, { NO .. "A200B100です。" })
        end)

        it("does not take a fix that could mean either of two places in its phrase", function()
          each_accept(NO .. "A100B10です。", { { #(NO .. "A100B10"), "0" } }, function(req)
            return { nsug(req, "A100B10", "10", "100") }
          end, { NO .. "A100B100です。" })
        end)

        local SIN = "Check sin(cos(x) and log(x."
        local function close_cos()
          return { sug("x", "x)", "cos(", ") and ") }
        end

        it("leaves the text when the word it fixes was rewritten", function()
          each_accept(
            SIN,
            { { #"Check sin(", "theta", #"cos(x" }, { #"Check sin(theta) and log(x", ")" } },
            close_cos,
            {
              "Check sin(theta) and log(x).",
            }
          )
        end)

        it("follows text typed before it", function()
          each_accept(SIN, { { 0, "Please c", 1 } }, close_cos, { "Please check sin(cos(x)) and log(x." })
        end)

        it("follows a line broken before it", function()
          each_accept(SIN, { { #"Check ", "\n" } }, close_cos, { "Check ", "sin(cos(x)) and log(x." })
        end)

        it("does not take a fix whose context fits two places equally", function()
          each_accept("Check f(x) and f(x.", { { #"Check f(x) and f(x", ")" } }, function()
            return { sug("x", "x)", "f(", "") }
          end, { "Check f(x) and f(x)." })
        end)

        it("does not move a fix to the same word after the user fixed the first by hand", function()
          each_accept("I saw teh cat near teh dog.", { { #"I saw ", "the", 3 } }, function()
            return { sug("teh", "the", "I saw ", " cat near") }
          end, { "I saw the cat near teh dog." })
        end)

        it("follows text typed before it once, after an earlier check of the same buffer", function()
          local b = open_buffer({ "訓練日程に確認した。" })
          vim.cmd("AiPolish")
          send('{"suggestions":[]}', "STOP")
          stream.cb({ status = 200, body = "" })
          popup.close()
          vim.cmd("AiPolish")
          vim.api.nvim_buf_set_text(b, 0, 0, 0, 0, { "さて、" })
          local s = nsug(requests[#requests], "確認した", "確認した", "確認する")
          send('{"suggestions":[' .. vim.json.encode(s) .. "]}", "STOP")
          stream.cb({ status = 200, body = "" })
          popup._actions.accept()
          assert.same({ "さて、訓練日程に確認する。" }, lines(b))
        end)

        it("places nothing once the buffer was read again", function()
          local file = vim.fn.tempname()
          vim.fn.writefile({ "We are goin home." }, file)
          popup.close()
          vim.cmd("edit! " .. vim.fn.fnameescape(file))
          local b = vim.api.nvim_get_current_buf()
          vim.cmd("AiPolish")
          vim.cmd("edit!")
          send('{"suggestions":[' .. suggestion("goin", "going", "We are ", " home.") .. "]}", "STOP")
          stream.cb({ status = 200, body = "" })
          assert.is_nil(session.get(b))
          assert.same({ "We are goin home." }, lines(b))
          vim.cmd("bwipeout!")
          vim.fn.delete(file)
        end)
      end)
    end)

    ---How many marks a check keeps in the buffer: of its range, and of where its fixes go.
    local function kept(b)
      local region = vim.api.nvim_create_namespace("ai-polish-region")
      local arrivals = require("ai-polish.arrivals").ns
      return {
        #vim.api.nvim_buf_get_extmarks(b, region, 0, -1, {}),
        #vim.api.nvim_buf_get_extmarks(b, arrivals, 0, -1, {}),
      }
    end

    it("keeps no mark of its range or of where its fixes go once it ends or is cancelled", function()
      for _, over in ipairs({ "ends", "is cancelled" }) do
        local b = open_buffer({ "teh cat adn dog" })
        vim.cmd("AiPolish")
        send('{"suggestions":[' .. suggestion("teh", "the", "", " cat"))
        assert.same({ 1, 1 }, kept(b), over)
        if over == "ends" then
          send("]}", "STOP")
          stream.cb({ status = 200, body = "" })
        else
          polish.cancel(b)
        end
        assert.same({ 0, 0 }, kept(b), over)
      end
    end)
  end)

  describe("when Jev finds nothing to fix", function()
    local jev_requests, gemini, gemini_body

    before_each(function()
      vim.env.TYPESAFE_API_KEY = "jev-key"
      polish.setup({ api_key = "k" })
      jev_requests, gemini = {}, nil
      http.post = function(req, cb)
        requests[#requests + 1] = req
        jev_requests[#jev_requests + 1] = { req = req, cb = cb }
        return { cancel = function() end }
      end
      http.stream = function(req, on_data, cb)
        requests[#requests + 1] = req
        gemini = { on_data = on_data, cb = cb }
        return { cancel = function() end }
      end
    end)

    -- Answers every Jev request: `mark` decides each bunsetsu, and `sentence` how sure the local
    -- check is that each sentence and phrase is fine (the text is correct when left out).
    local function answer_jev(mark, sentence)
      local pending = jev_requests
      jev_requests = {}
      for _, p in ipairs(pending) do
        local answers = {}
        for k, q in pairs(vim.json.decode(p.req.body).questions) do
          if q.type == "score" then
            local probabilities = { ["0"] = 1, ["1"] = 0, ["2"] = 0, ["3"] = 0, ["4"] = 0 }
            local legend = { ["0"] = "a", ["1"] = "b", ["2"] = "c", ["3"] = "d", ["4"] = "e" }
            answers[k] = { type = "score", score = 0, confidence = 0.9, probabilities = probabilities, legend = legend }
          elseif k:match("^[eb]%d") then
            answers[k] = { type = "noul", noul = mark }
          else
            answers[k] = { type = "noul", noul = k:match("^u_") and sentence or 0.99 }
          end
        end
        p.cb({ status = 200, body = vim.json.encode({ answers = answers }) })
      end
    end

    local function fix(near, before, after, category)
      local s = nsug({ body = gemini_body }, near, before, after)
      s.category = category
      return vim.json.encode(s)
    end

    -- Sends the next piece of Gemini's answer text as one server-sent event.
    local function send(piece, finish)
      local candidate = { content = { parts = { { text = piece } } }, finishReason = finish }
      gemini.on_data("data: " .. vim.json.encode({ candidates = { candidate } }) .. "\n\n")
    end

    -- The suggestion the review shows; nil while it says "no issues" (issue #51).
    local function shown()
      assert.is_true(popup.is_open())
      return popup.context().session:current()
    end

    -- A wording fix by default: only typos and grammar errors end the quiet.
    local function suggest(category)
      send('{"suggestions":[' .. fix("今日わ", "わ", "は", category or "style") .. "]}", "STOP")
      gemini.cb({ status = 200, body = "" })
    end

    it("says no issues and holds Gemini's suggestions until review", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      assert.truthy(last_message():find("no issues found", 1, true))
      suggest()
      assert.is_nil(shown())
      assert.is_nil(session.get(b))
      vim.cmd("AiPolish review")
      assert.is_true(popup.is_open())
      popup._actions.accept()
      assert.same({ "今日は良い天気です。" }, lines(b))
    end)

    -- Issue #51: the quiet check opens the review too, and S shows the rewrites Gemini writes.
    it("opens with no issues and shows Gemini's rewrites with S", function()
      polish.setup({ api_key = "k", locale = "ja" })
      local b = open_buffer({ "今日はめっちゃ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      assert.is_true(popup.is_open())
      local head = function()
        return vim.api.nvim_buf_get_lines(popup.context().buf, 0, 1, false)[1]
      end
      assert.truthy(head():find("問題なし", 1, true), head())
      send('{"suggestions":[' .. fix("めっちゃ", "めっちゃ", "とても", "spoken") .. "]}", "STOP")
      gemini.cb({ status = 200, body = "" })
      assert.truthy(head():find("問題なし · 書き言葉にするなら +1件", 1, true), head())
      vim.cmd("normal S")
      assert.equals("めっちゃ", popup.context().session:current().before)
      popup._actions.accept()
      assert.same({ "今日はとても良い天気です。" }, lines(b))
    end)

    it("turns the focused no-issues review to the typo fix that ends the quiet", function()
      polish.setup({ api_key = "k", locale = "ja" })
      open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      assert.is_nil(shown())
      -- While Gemini is still writing.
      send('{"suggestions":[' .. fix("今日わ", "わ", "は", "typo"))
      local head = vim.api.nvim_buf_get_lines(popup.context().buf, 0, 1, false)[1]
      assert.truthy(head:find("^誤字 · 警告"), head)
      vim.cmd("AiPolish cancel")
    end)

    it("(e) opens no review on the automatic evaluation", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0.9)
      suggest("typo")
      popup._actions.accept()
      assert.same({ "今日は良い天気です。" }, lines(b))
      assert.is_false(popup.is_open())
      assert.is_true(#jev_requests > 0)
      answer_jev(0)
      assert.is_false(popup.is_open())
    end)

    it("holds punctuation fixes too", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      suggest("punctuation")
      assert.is_nil(shown())
      assert.is_nil(session.get(b))
    end)

    for _, category in ipairs({ "typo", "grammar" }) do
      it(("shows a %s fix with what it held, as Kotobae"):format(category), function()
        local b = open_buffer({ "今日わ良い天気です。明日も晴れます。" })
        vim.cmd("AiPolish")
        gemini_body = requests[#requests].body
        answer_jev(0)
        send('{"suggestions":[' .. fix("晴れます", "晴れます", "晴れるでしょう", "style"))
        assert.is_nil(shown())
        send(", " .. fix("今日わ", "わ", "は", category))
        assert.is_true(popup.is_open())
        assert.equals(2, #session.get(b).items)
        send("]}", "STOP")
        gemini.cb({ status = 200, body = "" })
        popup._actions.accept()
        popup._actions.accept()
        assert.same({ "今日は良い天気です。明日も晴れるでしょう。" }, lines(b))
      end)
    end

    it("does not show a typo fix that arrives after the check was cleared", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      vim.cmd("AiPolish clear")
      suggest("typo")
      assert.is_false(popup.is_open())
      assert.is_nil(session.get(b))
    end)

    it("shows the held suggestions when the check is run again on the same text, as Kotobae's C", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      assert.truthy(last_message():find(":AiPolish again shows Gemini's suggestions", 1, true))
      suggest()
      local sent = #requests
      vim.cmd("AiPolish")
      assert.equals(sent, #requests)
      assert.is_true(popup.is_open())
      popup._actions.accept()
      assert.same({ "今日は良い天気です。" }, lines(b))
    end)

    it("shows the held suggestions while Gemini is still writing", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      vim.cmd("AiPolish")
      assert.falsy(last_message():find("already proofreading", 1, true))
      suggest()
      assert.is_true(popup.is_open())
      popup._actions.accept()
      assert.same({ "今日は良い天気です。" }, lines(b))
    end)

    it("checks again when the text changed since", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0)
      suggest()
      vim.api.nvim_buf_set_lines(b, 0, -1, false, { "明日わ雨です。" })
      local sent = #requests
      vim.cmd("AiPolish")
      assert.is_true(#requests > sent)
      assert.is_false(popup.is_open())
    end)

    it("shows suggestions as they come when Jev marks a bunsetsu", function()
      local b = open_buffer({ "今日わ良い天気です。" })
      vim.cmd("AiPolish")
      gemini_body = requests[#requests].body
      answer_jev(0.9)
      assert.falsy(last_message():find("no issues found", 1, true))
      suggest()
      assert.is_true(popup.is_open())
      popup._actions.accept()
      assert.same({ "今日は良い天気です。" }, lines(b))
    end)

    describe("when Jev rates the text above 1 with nothing marked", function()
      local progress = require("ai-polish.progress")
      local orig_start, labels

      before_each(function()
        labels, orig_start = {}, progress.start
        progress.start = function(bufnr)
          local spinner = orig_start(bufnr)
          local update = spinner.update
          function spinner.update(label)
            labels[#labels + 1] = label
            update(label)
          end
          return spinner
        end
      end)

      after_each(function()
        progress.start = orig_start
      end)

      local function suspected()
        local n = 0
        for _, m in ipairs(messages) do
          n = n + (m.msg:find("error suspected", 1, true) and 1 or 0)
        end
        return n
      end

      -- Kotobae says 文章に誤りの気配あり。Gemini で場所を確認中 instead of waiting with no sign why
      -- (umiyosh/kotobae#127).
      it("says once that an error is suspected and Gemini is locating it", function()
        local b = open_buffer({ "今日わ良い天気です。" })
        vim.cmd("AiPolish")
        gemini_body = requests[#requests].body
        -- The local check alone finds an error: level 2, as no mark confirms it.
        answer_jev(0, 0.3)
        assert.equals(1, suspected())
        assert.truthy(last_message():find("unnaturalness 2", 1, true))
        assert.falsy(last_message():find("no issues found", 1, true))
        assert.truthy(labels[#labels]:find("error suspected", 1, true))
        suggest()
        assert.is_true(popup.is_open())
        assert.equals(1, suspected())
        assert.falsy(labels[#labels]:find("error suspected", 1, true))
        popup._actions.accept()
        assert.same({ "今日は良い天気です。" }, lines(b))
      end)

      it("says nothing of it when Jev marks a bunsetsu or rates the text 1", function()
        open_buffer({ "今日わ良い天気です。" })
        vim.cmd("AiPolish")
        gemini_body = requests[#requests].body
        answer_jev(0.9, 0.3)
        suggest()
        vim.cmd("AiPolish clear")
        open_buffer({ "明日わ良い天気です。" })
        vim.cmd("AiPolish")
        answer_jev(0)
        assert.equals(0, suspected())
        vim.cmd("AiPolish cancel")
      end)
    end)
  end)
end)
