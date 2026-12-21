local session = require("ai-polish.session")

local function buf_with(lines)
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  return b
end

local function item(before, after, row, col)
  return {
    before = before,
    after = type(after) == "table" and after or { after },
    message = "",
    category = "typo",
    severity = "warning",
    row = row,
    col = col,
    end_row = row,
    end_col = col + #before,
  }
end

local function lines(b)
  return vim.api.nvim_buf_get_lines(b, 0, -1, false)
end

describe("session", function()
  it("accepts a candidate and keeps later suggestions anchored", function()
    local b = buf_with({ "teh cat adn dog" })
    local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
    assert.is_true(s:accept())
    s:accept()
    assert.same({ "the cat and dog" }, lines(b))
    assert.is_nil(session.get(b))
  end)

  it("picks the requested candidate", function()
    local b = buf_with({ "colour" })
    local s = session.create(b, { item("colour", { "color", "hue" }, 0, 0) })
    s:accept(2)
    assert.same({ "hue" }, lines(b))
  end)

  it("rejects without editing", function()
    local b = buf_with({ "teh" })
    local s = session.create(b, { item("teh", "the", 0, 0) })
    s:reject()
    assert.same({ "teh" }, lines(b))
    assert.is_nil(session.get(b))
  end)

  it("refuses to apply when the anchored text was edited", function()
    local b = buf_with({ "teh cat" })
    local s = session.create(b, { item("teh", "the", 0, 0) })
    vim.api.nvim_buf_set_text(b, 0, 1, 0, 2, { "E" })
    local ok, err = s:accept()
    assert.is_false(ok)
    assert.matches("changed", err)
    assert.same({ "tEh cat" }, lines(b))
  end)

  it("follows edits made above the suggestion", function()
    local b = buf_with({ "intro", "teh end" })
    local s = session.create(b, { item("teh", "the", 1, 0) })
    vim.api.nvim_buf_set_lines(b, 0, 0, false, { "new line" })
    assert.is_true(s:accept())
    assert.same({ "new line", "intro", "the end" }, lines(b))
  end)

  local function undo(b)
    vim.api.nvim_buf_call(b, function()
      vim.cmd("silent undo")
    end)
  end

  it("makes each accept its own undo step", function()
    local b = buf_with({ "teh cat adn dog" })
    local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
    s:accept()
    s:accept()
    undo(b)
    assert.same({ "the cat adn dog" }, lines(b))
    undo(b)
    assert.same({ "teh cat adn dog" }, lines(b))
  end)

  it("accept_all applies everything as one undo step", function()
    local b = buf_with({ "teh cat adn dog fsh" })
    local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8), item("fsh", "fish", 0, 16) })
    s:accept() -- separate step
    local applied, skipped = s:accept_all()
    assert.equals(2, applied)
    assert.equals(0, skipped)
    assert.same({ "the cat and dog fish" }, lines(b))
    undo(b)
    assert.same({ "the cat adn dog fsh" }, lines(b))
  end)

  describe("undo/redo", function()
    it("restores the text and the suggestion with the chosen candidate", function()
      local b = buf_with({ "teh colour adn" })
      local s = session.create(b, {
        item("teh", "the", 0, 0),
        item("colour", { "color", "hue" }, 0, 4),
        item("adn", "and", 0, 11),
      })
      s:move(1)
      s:accept(2)
      assert.same({ "teh hue adn" }, lines(b))
      local ok, choice = s:undo()
      assert.is_true(ok)
      assert.equals(2, choice)
      assert.same({ "teh colour adn" }, lines(b))
      assert.equals(3, #s.items)
      assert.equals("colour", s:current().before)
      assert.same({ 0, 4, 0, 10 }, { s:range(s:current()) })
    end)

    it("redoes the accept and removes the suggestion again", function()
      local b = buf_with({ "teh cat adn" })
      local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
      s:accept()
      s:undo()
      assert.is_true(s:redo())
      assert.same({ "the cat adn" }, lines(b))
      assert.equals(1, #s.items)
      assert.equals("adn", s:current().before)
      assert.is_true(s:undo())
      assert.same({ "teh cat adn" }, lines(b))
    end)

    it("undoes consecutive accepts one at a time", function()
      local b = buf_with({ "teh cat adn dog fsh" })
      local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8), item("fsh", "fish", 0, 16) })
      s:accept()
      s:accept()
      s:undo()
      assert.same({ "the cat adn dog fsh" }, lines(b))
      assert.equals("adn", s:current().before)
      s:undo()
      assert.same({ "teh cat adn dog fsh" }, lines(b))
      assert.equals("teh", s:current().before)
      assert.equals(3, #s.items)
    end)

    it("keeps a suggestion rejected after the accept rejected", function()
      local b = buf_with({ "teh cat adn" })
      local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
      s:accept()
      s:reject()
      assert.is_nil(session.get(b))
      assert.is_true(s:undo())
      assert.same({ "teh cat adn" }, lines(b))
      assert.equals(1, #s.items)
      assert.equals(s, session.get(b))
    end)

    it("does not record a stale accept", function()
      local b = buf_with({ "teh cat" })
      local s = session.create(b, { item("teh", "the", 0, 0) })
      vim.api.nvim_buf_set_text(b, 0, 1, 0, 2, { "E" })
      s:accept()
      local ok, err = s:undo()
      assert.is_false(ok)
      assert.matches("nothing", err)
      assert.same({ "tEh cat" }, lines(b))
    end)

    it("refuses to undo after a manual edit", function()
      local b = buf_with({ "teh cat adn" })
      local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
      s:accept()
      vim.api.nvim_buf_set_text(b, 0, 4, 0, 7, { "dog" })
      local ok, err = s:undo()
      assert.is_false(ok)
      assert.matches("changed", err)
      assert.same({ "the dog adn" }, lines(b))
    end)

    it("clears redo after a new accept", function()
      local b = buf_with({ "teh cat adn" })
      local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
      s:accept()
      s:undo()
      s:move(1)
      s:accept()
      local ok, err = s:redo()
      assert.is_false(ok)
      assert.matches("nothing", err)
      assert.same({ "teh cat and" }, lines(b))
    end)
  end)

  -- Issue #48: a replacement lands on the edge of a suggestion that touches it.
  describe("suggestions whose spans touch", function()
    local function touching()
      local b = buf_with({ "今日わめっちゃ" })
      return b, session.create(b, { item("わ", "は", 0, 6), item("めっちゃ", "とても", 0, 9) })
    end

    it("keeps the next one after the earlier one is accepted", function()
      local b, s = touching()
      assert.is_true(s:accept())
      assert.equals(0, s:prune())
      assert.equals("めっちゃ", s:current().before)
      assert.is_true(s:accept())
      assert.same({ "今日はとても" }, lines(b))
    end)

    it("keeps the earlier one after the next one is accepted", function()
      local b, s = touching()
      s:move(1)
      assert.is_true(s:accept())
      assert.equals(0, s:prune())
      assert.equals("わ", s:current().before)
      assert.is_true(s:accept())
      assert.same({ "今日はとても" }, lines(b))
    end)

    it("rejects the next one after the earlier one is accepted", function()
      local b, s = touching()
      s:accept()
      assert.equals(0, s:prune())
      s:reject()
      assert.same({ "今日はめっちゃ" }, lines(b))
      assert.is_nil(session.get(b))
    end)

    it("accept_all applies both", function()
      local b, s = touching()
      local applied, skipped = s:accept_all()
      assert.equals(2, applied)
      assert.equals(0, skipped)
      assert.same({ "今日はとても" }, lines(b))
    end)

    it("still drops one whose text gets an insertion inside it", function()
      local b, s = touching()
      vim.api.nvim_buf_set_text(b, 0, 12, 0, 12, { "X" })
      assert.equals(1, s:prune())
      assert.equals("わ", s:current().before)
    end)

    it("undoing the earlier accept keeps the next one", function()
      local b, s = touching()
      s:accept()
      assert.is_true(s:undo())
      assert.same({ "今日わめっちゃ" }, lines(b))
      assert.equals(0, s:prune())
      s:move(1)
      assert.is_true(s:accept())
      assert.same({ "今日わとても" }, lines(b))
    end)
  end)

  -- Text typed at a span's edge stays outside it, so a suggestion that only adds text there
  -- must not add it a second time once the user typed it by hand.
  describe("a suggestion that only adds text the user already typed", function()
    it("is refused on accept", function()
      local b = buf_with({ "本読む。" })
      local s = session.create(b, { item("本", "本を", 0, 0) })
      vim.api.nvim_buf_set_text(b, 0, 3, 0, 3, { "を" })
      local ok, err = s:accept()
      assert.is_false(ok)
      assert.matches("changed", err)
      assert.same({ "本を読む。" }, lines(b))
    end)

    it("is skipped by accept_all, before or after the span", function()
      local b = buf_with({ "今日晴れています" })
      local s = session.create(b, { item("晴れ", "は晴れ", 0, 6), item("す", "す。", 0, 21) })
      vim.api.nvim_buf_set_text(b, 0, 6, 0, 6, { "は" })
      vim.api.nvim_buf_set_text(b, 0, 27, 0, 27, { "。" })
      local applied, skipped = s:accept_all()
      assert.equals(0, applied)
      assert.equals(2, skipped)
      assert.same({ "今日は晴れています。" }, lines(b))
    end)

    -- The text a suggestion adds may already be next to it in the text it was made for:
    -- 「（初級」→「（初級）」 closes 「資料（」 in 「資料（正読の練習（初級）を…」.
    describe("when the text already had it there", function()
      local PAREN = "資料（正読の練習（初級）を配った。"
      local CLOSED = "資料（正読の練習（初級））を配った。"
      local at = #"資料（正読の練習"

      it("adds it", function()
        local b = buf_with({ PAREN })
        local s = session.create(b, { item("（初級", "（初級）", 0, at) })
        assert.is_true(s:accept())
        assert.same({ CLOSED }, lines(b))
      end)

      it("adds it with accept_all", function()
        local b = buf_with({ PAREN })
        local s = session.create(b, { item("（初級", "（初級）", 0, at) })
        assert.equals(1, (s:accept_all()))
        assert.same({ CLOSED }, lines(b))
      end)

      it("is refused once the user typed one more, at the span or past the old one", function()
        for _, typed_at in ipairs({ at + #"（初級", at + #"（初級）" }) do
          local b = buf_with({ PAREN })
          local s = session.create(b, { item("（初級", "（初級）", 0, at) })
          vim.api.nvim_buf_set_text(b, 0, typed_at, 0, typed_at, { "）" })
          assert.is_false((s:accept()))
          assert.same({ CLOSED }, lines(b))
        end
      end)

      it("adds it after edits elsewhere on the line", function()
        local b = buf_with({ PAREN })
        local s = session.create(b, { item("（初級", "（初級）", 0, at) })
        vim.api.nvim_buf_set_text(b, 0, 0, 0, 0, { "）" })
        vim.api.nvim_buf_set_text(b, 0, #"）" + #PAREN, 0, #"）" + #PAREN, { "）" })
        assert.is_true(s:accept())
        assert.same({ "）" .. CLOSED .. "）" }, lines(b))
      end)

      it("is refused once the user typed one more before the span", function()
        local b = buf_with({ "「「はい」と言った。" })
        local s = session.create(b, { item("はい", "「はい", 0, #"「「") })
        assert.is_true(s:accept())
        assert.same({ "「「「はい」と言った。" }, lines(b))
        b = buf_with({ "「「はい」と言った。" })
        s = session.create(b, { item("はい", "「はい", 0, #"「「") })
        vim.api.nvim_buf_set_text(b, 0, #"「「", 0, #"「「", { "「" })
        assert.is_false((s:accept()))
      end)
    end)

    -- 「会場」→「会場に」 next to 「行く」→「にぎやかな所へ行く」: the に the other one puts there
    -- is not one the user typed.
    describe("next to a suggestion that adds the same text", function()
      local BOTH = "会場ににぎやかな所へ行く。"

      local function next_to()
        local b = buf_with({ "会場行く。" })
        local s = session.create(
          b,
          { item("会場", "会場に", 0, 0), item("行く", "にぎやかな所へ行く", 0, #"会場") }
        )
        return b, s
      end

      it("applies both with accept_all", function()
        local b, s = next_to()
        assert.equals(2, (s:accept_all()))
        assert.same({ BOTH }, lines(b))
      end)

      it("applies both when the later one is accepted first", function()
        local b, s = next_to()
        s:move(1)
        assert.is_true(s:accept())
        assert.is_true(s:accept())
        assert.same({ BOTH }, lines(b))
      end)

      it("applies both in order", function()
        local b, s = next_to()
        assert.is_true(s:accept())
        assert.is_true(s:accept())
        assert.same({ BOTH }, lines(b))
      end)

      it("refuses the first when the user typed its に", function()
        local b, s = next_to()
        vim.api.nvim_buf_set_text(b, 0, #"会場", 0, #"会場", { "に" })
        s:move(1)
        assert.is_true(s:accept())
        assert.is_false((s:accept()))
        assert.same({ BOTH }, lines(b))
      end)

      it("refuses the first when the user typed its に after the later one was undone", function()
        local b, s = next_to()
        s:move(1)
        assert.is_true(s:accept())
        assert.is_true(s:undo())
        vim.api.nvim_buf_set_text(b, 0, #"会場", 0, #"会場", { "に" })
        s:move(-1)
        assert.equals("会場", s:current().before)
        assert.is_false((s:accept()))
        assert.same({ "会場に行く。" }, lines(b))
      end)

      it("applies both after the later one is undone and redone", function()
        local b, s = next_to()
        s:move(1)
        assert.is_true(s:accept())
        assert.is_true(s:undo())
        assert.is_true(s:redo())
        assert.equals("会場", s:current().before)
        assert.is_true(s:accept())
        assert.same({ BOTH }, lines(b))
      end)
    end)

    it("does not take the line break at the end of a line for a typed one", function()
      local b = buf_with({ "終わり。", "次の段落" })
      local s = session.create(b, { item("。", "。\n", 0, 9) })
      assert.is_true(s:accept())
      assert.same({ "終わり。", "", "次の段落" }, lines(b))
    end)

    it("does not take the line break before the start of a line for a typed one", function()
      local b = buf_with({ "終わり。", "次の段落" })
      local s = session.create(b, { item("次", "\n次", 1, 0) })
      assert.is_true(s:accept())
      assert.same({ "終わり。", "", "次の段落" }, lines(b))
    end)
  end)

  it("prune drops suggestions whose text was removed", function()
    local b = buf_with({ "teh cat adn" })
    local s = session.create(b, { item("teh", "the", 0, 0), item("adn", "and", 0, 8) })
    vim.api.nvim_buf_set_text(b, 0, 0, 0, 4, { "" })
    assert.equals(1, s:prune())
    assert.equals("adn", s:current().before)
  end)

  it("moves cyclically", function()
    local b = buf_with({ "a b c" })
    local s = session.create(b, { item("a", "A", 0, 0), item("b", "B", 0, 2), item("c", "C", 0, 4) })
    s:move(-1)
    assert.equals("c", s:current().before)
    s:move(1)
    assert.equals("a", s:current().before)
  end)

  it("adds arriving suggestions by position and keeps the current one current", function()
    local b = buf_with({ "teh cat adn dog wiht" })
    local s = session.create(b, { item("adn", "and", 0, 8) })
    s:add({ item("wiht", "with", 0, 16), item("teh", "the", 0, 0) })
    assert.same(
      { "teh", "adn", "wiht" },
      vim.tbl_map(function(it)
        return it.before
      end, s.items)
    )
    assert.equals("adn", s:current().before)
  end)

  it("comes back when a suggestion arrives after every earlier one was handled", function()
    local b = buf_with({ "teh cat adn dog" })
    local s = session.create(b, { item("teh", "the", 0, 0) })
    s:accept()
    assert.is_nil(session.get(b))
    s:add({ item("adn", "and", 0, 8) })
    assert.equals(s, session.get(b))
    assert.equals("adn", s:current().before)
  end)

  -- Rewrites into written style (category "spoken") stay out of the review until the user asks
  -- for written style with S (issue #16, Kotobae #77).
  describe("written style", function()
    local function rewrite(before, after, row, col)
      local it = item(before, after, row, col)
      it.category, it.severity = "spoken", "suggestion"
      return it
    end

    local function befores(list)
      return vim.tbl_map(function(it)
        return it.before
      end, list)
    end

    -- The text under each highlighted suggestion, as the user sees it in the buffer.
    local function underlined(b)
      local out = {}
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, session.ns, 0, -1, { details = true })) do
        if m[4].hl_group then
          out[#out + 1] = table.concat(vim.api.nvim_buf_get_text(b, m[2], m[3], m[4].end_row, m[4].end_col, {}), "\n")
        end
      end
      return out
    end

    it("holds rewrites back and shows them, in place, only while written style is on", function()
      local b = buf_with({ "teh cat めっちゃ adn" })
      local s = session.create(
        b,
        { item("teh", "the", 0, 0), rewrite("めっちゃ", "とても", 0, 8), item("adn", "and", 0, 21) }
      )
      assert.same({ "teh", "adn" }, befores(s.items))
      assert.same({ "めっちゃ" }, befores(s.held))
      assert.same({ "teh", "adn" }, underlined(b))
      assert.is_false(s.written)

      s:move(1)
      assert.is_true(s:toggle_written())
      assert.same({ "teh", "めっちゃ", "adn" }, befores(s.items))
      assert.same({}, s.held)
      assert.same({ "teh", "めっちゃ", "adn" }, underlined(b))
      assert.equals("adn", s:current().before)

      s:move(-1)
      assert.equals("めっちゃ", s:current().before)
      assert.is_false(s:toggle_written())
      assert.same({ "teh", "adn" }, befores(s.items))
      assert.same({ "めっちゃ" }, befores(s.held))
      -- The hidden rewrite was current; the next suggestion after it is.
      assert.equals("adn", s:current().before)
    end)

    it("shows rewrites that arrive while written style is on and holds those that arrive while it is off", function()
      local b = buf_with({ "teh めっちゃ adn すごく" })
      local s = session.create(b, { item("teh", "the", 0, 0) })
      s:add({ rewrite("めっちゃ", "とても", 0, 4) })
      assert.same({ "teh" }, befores(s.items))
      s:toggle_written()
      s:add({ rewrite("すごく", "非常に", 0, 21), item("adn", "and", 0, 17) })
      assert.same({ "teh", "めっちゃ", "adn", "すごく" }, befores(s.items))
    end)

    it("stays open while only held rewrites are left, and applies them once shown", function()
      local b = buf_with({ "teh めっちゃ" })
      local s = session.create(b, { item("teh", "the", 0, 0), rewrite("めっちゃ", "とても", 0, 4) })
      s:accept()
      assert.equals(s, session.get(b))
      assert.is_nil(s:current())
      s:toggle_written()
      assert.is_true(s:accept())
      assert.same({ "the とても" }, lines(b))
      assert.is_nil(session.get(b))
    end)

    it("starts a review that holds nothing but rewrites", function()
      local b = buf_with({ "めっちゃ" })
      local s = session.create(b, { rewrite("めっちゃ", "とても", 0, 0) })
      assert.equals(s, session.get(b))
      assert.same({}, s.items)
      assert.same({}, underlined(b))
    end)

    it("accepts and rejects all of what is shown and keeps the held rewrites", function()
      local b = buf_with({ "teh めっちゃ adn" })
      local s = session.create(
        b,
        { item("teh", "the", 0, 0), rewrite("めっちゃ", "とても", 0, 4), item("adn", "and", 0, 17) }
      )
      assert.equals(2, (s:accept_all()))
      assert.same({ "the めっちゃ and" }, lines(b))
      assert.same({ "めっちゃ" }, befores(s.held))
      assert.equals(s, session.get(b))
      s:reject_all()
      assert.same({ "めっちゃ" }, befores(s.held))
      s:toggle_written()
      s:reject_all()
      assert.is_nil(session.get(b))
    end)

    it("holds an undone rewrite again when written style was turned off since", function()
      local b = buf_with({ "めっちゃ teh" })
      local s = session.create(b, { rewrite("めっちゃ", "とても", 0, 0), item("teh", "the", 0, 13) })
      s:toggle_written()
      s:move(-1)
      s:accept()
      assert.same({ "とても teh" }, lines(b))
      s:toggle_written()
      assert.is_true((s:undo()))
      assert.same({ "めっちゃ teh" }, lines(b))
      assert.same({ "teh" }, befores(s.items))
      assert.same({ "めっちゃ" }, befores(s.held))
      assert.is_true(s:redo())
      assert.same({ "とても teh" }, lines(b))
      assert.same({}, s.held)
    end)

    it("drops a held rewrite whose text was edited", function()
      local b = buf_with({ "teh めっちゃ" })
      local s = session.create(b, { item("teh", "the", 0, 0), rewrite("めっちゃ", "とても", 0, 4) })
      vim.api.nvim_buf_set_text(b, 0, 4, 0, 7, { "" })
      s:prune()
      assert.same({}, s.held)
    end)
  end)
end)
