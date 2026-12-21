-- Cases ported from Kotobae's src-tauri/src/services/gemini/numbered_tests.rs.
local numbered = require("ai-polish.numbered")

---Units cut at the given substrings, all in one sentence.
local function split(text, cuts)
  local starts = {}
  for i, c in ipairs(cuts) do
    starts[i] = assert(text:find(c, starts[i - 1] and starts[i - 1] + 2 or 1, true)) - 1
  end
  local units = {}
  for i, s in ipairs(starts) do
    units[i] = { n = i, from = s, to = starts[i + 1] or #text, sentence = 1 }
  end
  return { units = units, sentences = { { from = 0, to = #text } } }
end

local function fix(from, to, before, after, category)
  return { from = from, to = to, before = before, after = after, category = category or "typo", message = "理由" }
end

describe("numbered", function()
  it("numbers each bunsetsu in the text sent", function()
    local text = "訓練日程に確認した。"
    assert.equals(
      "〔1〕訓練日程に〔2〕確認した。",
      numbered.text(text, split(text, { "訓練", "確認" }))
    )
  end)

  it("keeps what lies between units, such as spaces and line breaks", function()
    local text = "前の文。\n次 の文。"
    local s = {
      units = {
        { n = 1, from = 0, to = #"前の文。" },
        { n = 2, from = #"前の文。\n", to = #"前の文。\n次" },
        { n = 3, from = #"前の文。\n次 ", to = #text },
      },
    }
    assert.equals("〔1〕前の文。\n〔2〕次 〔3〕の文。", numbered.text(text, s))
  end)

  it("places a fix on the exact text it names inside its range", function()
    local text = "訓練日程に確認した。"
    local s = numbered.place(
      text,
      split(text, { "訓練", "確認" }),
      fix(1, 2, "日程に確認", { "日程を確認" }, "grammar")
    )
    assert.equals("日程に確認", s.before)
    assert.equals(#"訓練", s.start)
    assert.equals(#"訓練日程に確認", s.finish)
    assert.equals("訓練", s.context_before)
    assert.equals("した。", s.context_after)
    assert.same({ "日程を確認" }, s.after)
    assert.equals("grammar", s.category)
  end)

  it("ignores numbers Gemini copied into before", function()
    local text = "いまいち、いまいち理解できない"
    local s = numbered.place(
      text,
      split(text, { "いまいち、", "いまいち理解", "できない" }),
      fix(1, 2, "いまいち、〔2〕いまいち", { "いまいち" }, "style")
    )
    assert.equals("いまいち、いまいち", s.before)
  end)

  it("drops a fix whose text is not inside its range", function()
    -- Applying it would replace text Gemini never quoted.
    local text = "訓練日程に確認した。"
    local units = split(text, { "訓練", "確認" })
    assert.is_nil(numbered.place(text, units, fix(1, 1, "確認した", { "確認する" })))
    assert.is_nil(numbered.place(text, units, fix(1, 2, "考えらえる", { "考えられる" })))
  end)

  describe("with characters Gemini added to before", function()
    local text = "会議は15時からです、、場所は7階のB会議室です。"
    local units = split(text, { "会議は", "15時", "場所は", "7階の", "B", "会議室" })

    it("reads past them and takes them out of the alternatives too", function()
      -- Gemini wrote 「からですが、、」→「からですが、」 for 「からです、、」 in 9 of 72 answers, and
      -- the duplicated comma was never shown (Kotobae #114). The 「が」 is in neither the text nor
      -- the change Gemini meant, so it comes out of both.
      local s = numbered.place(text, units, fix(2, 2, "からですが、、", { "からですが、" }, "punctuation"))
      assert.equals("からです、、", s.before)
      assert.equals(#"会議は15時", s.start)
      assert.same({ "からです、" }, s.after)
    end)

    it("keeps alternatives that already leave them out, each once", function()
      local s = numbered.place(
        text,
        units,
        fix(2, 2, "からですが、、", { "からです、", "からです。" }, "punctuation")
      )
      assert.same({ "からです、", "からです。" }, s.after)
      s = numbered.place(
        text,
        units,
        fix(2, 2, "からですが、、", { "からです、", "からですが、" }, "punctuation")
      )
      assert.same({ "からです、" }, s.after)
    end)

    it("still drops a before that is not the text plus one or two characters", function()
      -- Three added characters are no longer a slip of the copy.
      assert.is_nil(
        numbered.place(text, units, fix(2, 2, "からですけれど、、", { "からですけれど、" }))
      )
      -- A character written in place of another names text that is not there.
      assert.is_nil(numbered.place(text, units, fix(2, 2, "からでず、、", { "からでず、" })))
      -- At either end of before, an added character cannot be told from a replaced one.
      assert.is_nil(numbered.place(text, units, fix(2, 2, "がらです、、", { "がらです、" })))
      assert.is_nil(numbered.place(text, units, fix(2, 2, "からです、。", { "からです。" })))
    end)
  end)

  it("takes in the mark that already follows a fix ending with it", function()
    -- Adopting 「すすん」→「。」 before an existing 「。」 left 「。。」 (Kotobae #76).
    local text = "設定を進めたすすん。"
    local units = split(text, { "設定を", "進めたすすん。" })
    local s = numbered.place(text, units, fix(2, 2, "すすん", { "。" }))
    assert.equals("すすん。", s.before)
    assert.same({ "。" }, s.after)
    assert.equals("", s.context_after)
    -- Other alternatives keep the mark they would have kept.
    s = numbered.place(text, units, fix(2, 2, "すすん", { "。", "ね" }))
    assert.same({ "。", "ね。" }, s.after)
    -- Part of a run of marks: the fix now covers the whole run.
    text = "進めた。。。。"
    s = numbered.place(text, split(text, { "進めた" }), fix(1, 1, "。。。", { "。" }, "punctuation"))
    assert.equals("。。。。", s.before)
  end)

  it("leaves a fix alone when the next mark differs", function()
    local text = "進めたすすん、次へ。"
    local s =
      numbered.place(text, split(text, { "進めたすすん、", "次へ。" }), fix(1, 1, "すすん", { "。" }))
    assert.equals("すすん", s.before)
  end)

  it("drops alternatives that change nothing", function()
    local text = "洗濯ばさみを使う。"
    local units = split(text, { "洗濯", "使う" })
    assert.is_nil(numbered.place(text, units, fix(1, 1, "洗濯ばさみ", { "洗濯ばさみ" })))
    local kept =
      numbered.place(text, units, fix(1, 1, "洗濯ばさみ", { "洗濯ばさみ", "洗濯バサミ" }, "style"))
    assert.same({ "洗濯バサミ" }, kept.after)
  end)

  it("places a repeated text in the unit Gemini named", function()
    local text = "ああ。ああ。"
    local s = numbered.place(text, split(text, { "ああ。", "ああ。" }), fix(2, 2, "ああ", { "いい" }))
    assert.equals(#"ああ。", s.start)
  end)

  it("rejects numbers outside the text", function()
    local text = "訓練日程に確認した。"
    local units = split(text, { "訓練", "確認" })
    assert.is_nil(numbered.place(text, units, fix(0, 1, "訓練", { "演習" })))
    assert.is_nil(numbered.place(text, units, fix(2, 3, "確認", { "承認" })))
    assert.is_nil(numbered.place(text, units, fix(2, 1, "確認", { "承認" })))
  end)

  -- Issue #46: a typo lies in one word, so a typo fix that changes phrases apart holds more than
  -- one fix, each to be accepted on its own.
  describe("a typo fix over phrases apart", function()
    local text = "目視による正読に移行したいけど、それは有料だ。"
    local units = split(text, { "目視に", "よる", "正読に", "移行", "それは", "有料" })
    local MIXED = "正読に移行したいけど、"
    local REWORDED =
      { "移行したいけど、", "移行したいけど、", { "移行したいけれど、" }, "typo" }

    local function placed(after, category)
      local list = numbered.place_all(text, units, { fix(3, 4, MIXED, after, category) })
      return list
    end

    local function shown(list)
      return vim.tbl_map(function(s)
        return { text:sub(s.start + 1, s.finish), s.before, s.after, s.category }
      end, list)
    end

    it("is placed as one fix per phrase it changes", function()
      local got = placed({ "精読に移行したいけれど、" })
      local typo = { "正読に", "正読に", { "精読に" }, "typo" }
      assert.same({ typo, REWORDED }, shown(got))
      assert.equals("目視による", got[1].context_before)
      assert.equals("移行したいけど、そ", got[1].context_after:sub(1, #"移行したいけど、そ"))
      assert.equals("理由", got[2].message)
    end)

    it("gives each phrase its part of every candidate, in order", function()
      local typo = { "正読に", "正読に", { "精読に", "熟読に" }, "typo" }
      local reworded = {
        "移行したいけど、",
        "移行したいけど、",
        { "移行したいけれど、", "移行したいけれども、" },
        "typo",
      }
      local after = { "精読に移行したいけれど、", "熟読に移行したいけれども、" }
      assert.same({ typo, reworded }, shown(placed(after)))
    end)

    it("stays one fix when a candidate leaves one of the phrases as it is", function()
      local after = { "精読に移行したいけど、", "精読に移行したいけれど、" }
      assert.same({ { MIXED, MIXED, after, "typo" } }, shown(placed(after)))
    end)

    it("splits where a change starts or ends with a phrase", function()
      local reworded =
        { "移行したいけど、", "移行したいけど、", { "転向したいけど、" }, "typo" }
      local typo = { "正読に", "正読に", { "精読に" }, "typo" }
      assert.same({ typo, reworded }, shown(placed({ "精読に転向したいけど、" })))
      typo = { "正読に", "正読に", { "精読へ" }, "typo" }
      assert.same({ typo, REWORDED }, shown(placed({ "精読へ移行したいけれど、" })))
    end)

    it("stays one fix when it inserts where the phrases meet", function()
      assert.equals(1, #placed({ "精読に、移行したいけど、" }))
    end)

    it("stays one fix when it changes one phrase", function()
      local whole = { MIXED, MIXED, { "精読に移行したいけど、" }, "typo" }
      assert.same({ whole }, shown(placed({ "精読に移行したいけど、" })))
    end)

    it("stays one fix when its changes meet where the phrases meet", function()
      assert.equals(1, #placed({ "精読を以降したいけど、" }))
    end)

    it("stays one fix when it is not a typo", function()
      assert.equals(1, #placed({ "精読に移行したいけれど、" }, "grammar"))
      assert.equals(1, #placed({ "精読に移行したいけれど、" }, "spoken"))
    end)
  end)

  -- What accepting gives: candidate `pick(s)` (the first by default, none when nil) of each
  -- placed fix, applied to the text.
  describe("accepting a typo fix over phrases apart", function()
    local function applied(text, list, pick)
      for i = #list, 1, -1 do
        local s = list[i]
        local a = (pick or function(x)
          return x.after[1]
        end)(s, i)
        if a then
          text = text:sub(1, s.start) .. a .. text:sub(s.finish + 1)
        end
      end
      return text
    end

    local function each(n)
      return function(s)
        return s.after[n]
      end
    end

    it("gives each candidate as Gemini wrote it when candidates change different phrases", function()
      local text = "日付は5月1日で、曜日は金曜日です。"
      local units = split(text, { "日付は", "5月", "曜日は", "金曜日" })
      local candidates = { "5月1日で、曜日は木曜日", "5月2日で、曜日は金曜日" }
      local list = numbered.place_all(text, units, { fix(2, 4, "5月1日で、曜日は金曜日", candidates) })
      assert.equals("日付は5月1日で、曜日は木曜日です。", applied(text, list))
      assert.equals("日付は5月2日で、曜日は金曜日です。", applied(text, list, each(2)))
    end)

    it("keeps けど when the first candidate fixes only the typo", function()
      local text = "目視による正読に移行したいけど、それは有料だ。"
      local units = split(text, { "目視に", "よる", "正読に", "移行", "それは", "有料" })
      local candidates = { "精読に移行したいけど、", "精読に移行したいけれど、" }
      local list = numbered.place_all(text, units, { fix(3, 4, "正読に移行したいけど、", candidates) })
      assert.equals("目視による精読に移行したいけど、それは有料だ。", applied(text, list))
    end)

    it("lets the typo be accepted alone", function()
      local text = "目視による正読に移行したいけど、それは有料だ。"
      local units = split(text, { "目視に", "よる", "正読に", "移行", "それは", "有料" })
      local list = numbered.place_all(
        text,
        units,
        { fix(3, 4, "正読に移行したいけど、", { "精読に移行したいけれど、" }) }
      )
      local first = function(s, i)
        return i == 1 and s.after[1] or nil
      end
      assert.equals("目視による精読に移行したいけど、それは有料だ。", applied(text, list, first))
      assert.equals("目視による精読に移行したいけれど、それは有料だ。", applied(text, list))
    end)

    it("keeps a swap of two words whole", function()
      local text = "西から日が昇り、東に沈む。"
      local units = split(text, { "西から", "日が", "昇り", "東に", "沈む" })
      local list =
        numbered.place_all(text, units, { fix(1, 4, "西から日が昇り、東", { "東から日が昇り、西" }) })
      assert.equals(1, #list)
      assert.equals("東から日が昇り、西に沈む。", applied(text, list))
    end)

    it("keeps a swap inside two words whole", function()
      local text = "この商品は税込み1000円で、税抜き1100円です。"
      local units = split(text, { "この", "商品は", "税込み", "税抜き" })
      local list = numbered.place_all(
        text,
        units,
        { fix(3, 4, "税込み1000円で、税抜き", { "税抜き1000円で、税込み" }) }
      )
      assert.equals(1, #list)
      assert.equals("この商品は税抜き1000円で、税込み1100円です。", applied(text, list))
    end)

    it("keeps a fix whole when two candidates share a phrase's part", function()
      local text = "日付は5月3日で、曜日は月曜日です。"
      local units = split(text, { "日付は", "5月", "曜日は", "月曜日" })
      local candidates =
        { "5月1日で、曜日は木曜日", "5月8日で、曜日は木曜日", "5月2日で、曜日は金曜日" }
      local list = numbered.place_all(text, units, { fix(2, 4, "5月3日で、曜日は月曜日", candidates) })
      assert.equals(1, #list)
      for n, c in ipairs(candidates) do
        assert.equals("日付は" .. c .. "です。", applied(text, list, each(n)))
      end
    end)

    it("closes a bracket already closed after the fix, from a placed fix", function()
      local text = "資料（正読の練習（初級）を配った。"
      local units = split(text, { "資料", "（正読の", "練習", "（初級）を", "配った。" })
      local list =
        numbered.place_all(text, units, { fix(2, 4, "正読の練習（初級", { "精読の練習（初級）" }) })
      local b = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(b, 0, -1, false, { text })
      local items = vim.tbl_map(function(s)
        return vim.tbl_extend("force", s, { row = 0, col = s.start, end_row = 0, end_col = s.finish })
      end, list)
      local s = require("ai-polish.session").create(b, items)
      s:accept_all()
      assert.same(
        { "資料（精読の練習（初級））を配った。" },
        vim.api.nvim_buf_get_lines(b, 0, -1, false)
      )
    end)

    it("still splits the same typo fixed in two phrases", function()
      local text = "正読に移り、正読を続ける。"
      local units = split(text, { "正読に", "移り、", "正読を", "続ける" })
      local list =
        numbered.place_all(text, units, { fix(1, 3, "正読に移り、正読", { "精読に移り、精読" }) })
      assert.equals(2, #list)
      assert.equals(
        "精読に移り、正読を続ける。",
        applied(text, list, function(s, i)
          return i == 1 and s.after[1] or nil
        end)
      )
    end)
  end)

  it("drops a fix whose text is twice in its units, apart", function()
    local text = "部品番号はA100B10です。"
    local units = split(text, { "部品番号は", "A100B10です。" })
    local placed, dropped = numbered.place_all(text, units, { fix(2, 2, "10", { "100" }) })
    assert.same({}, placed)
    assert.equals(1, dropped)
  end)

  it("keeps a fix of the phrase between the parts of a typo fix, in either order", function()
    local text = "正読の試料をみんなに配ったけど、"
    local units = split(text, { "正読の", "試料を", "みんなに", "配ったけど、" })
    local ends = fix(1, 4, text, { "精読の試料をみんなに配ったけれど、" })
    local middle = fix(2, 2, "試料", { "資料" })
    for _, raws in ipairs({ { ends, middle }, { middle, ends } }) do
      local placed = require("ai-polish.text").resolve(text, (numbered.place_all(text, units, raws)))
      assert.equals(3, #placed)
      local b = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(b, 0, -1, false, { text })
      local items = vim.tbl_map(function(s)
        return vim.tbl_extend("force", s, { row = 0, col = s.start, end_row = 0, end_col = s.finish })
      end, placed)
      local s = require("ai-polish.session").create(b, items)
      s:accept()
      s:accept()
      s:reject()
      assert.same({ "精読の資料をみんなに配ったけど、" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    end
  end)

  it("places every fix and counts the ones it drops", function()
    local text = "訓練日程に確認した。"
    local units = split(text, { "訓練", "確認" })
    local placed, dropped = numbered.place_all(text, units, {
      fix(2, 2, "確認した", { "確認する" }),
      fix(1, 1, "確認", { "承認" }),
    })
    assert.equals(1, #placed)
    assert.equals(1, dropped)
  end)
end)
