-- UI locale: labels shown in the popup and the language Gemini writes explanations in.
local M = {}

M.supported = { "en", "ja", "zh", "zh-Hans", "zh-Hant" }

-- How the prompt names each language.
local LANGUAGE = {
  en = "English",
  ja = "Japanese",
  zh = "Simplified Chinese",
  ["zh-Hant"] = "Traditional Chinese",
}

-- Category / severity labels, the note on written style in the popup header (issue #16), and what
-- the popup says when there is nothing to fix or to rewrite (issue #51).
-- English uses the schema values as-is.
local LABELS = {
  en = {
    spoken = "written style",
    written_held = "written style +%d",
    written_on = "written style on",
    no_issues = "no issues",
    written_none = "nothing to rewrite into written style",
  },
  ja = {
    typo = "誤字",
    grammar = "文法",
    style = "文体",
    punctuation = "句読点",
    clarity = "明瞭さ",
    consistency = "表記ゆれ",
    spoken = "書き言葉",
    written_held = "書き言葉にするなら +%d件",
    written_on = "書き言葉で表示中",
    no_issues = "問題なし",
    written_none = "書き言葉にする所はありません",
    critical = "重大",
    warning = "警告",
    suggestion = "提案",
    info = "情報",
  },
  ["zh-Hant"] = {
    typo = "錯別字",
    grammar = "語法",
    style = "文體",
    punctuation = "標點",
    clarity = "清晰度",
    consistency = "一致性",
    spoken = "書面語",
    written_held = "改為書面語 +%d 則",
    written_on = "書面語顯示中",
    no_issues = "沒有問題",
    written_none = "沒有需要改為書面語的地方",
    critical = "嚴重",
    warning = "警告",
    suggestion = "建議",
    info = "提示",
  },
  zh = {
    typo = "错别字",
    grammar = "语法",
    style = "文体",
    punctuation = "标点",
    clarity = "清晰度",
    consistency = "一致性",
    spoken = "书面语",
    written_held = "改为书面语 +%d 条",
    written_on = "书面语显示中",
    no_issues = "没有问题",
    written_none = "没有需要改为书面语的地方",
    critical = "严重",
    warning = "警告",
    suggestion = "建议",
    info = "提示",
  },
}

---Map a locale string such as "ja_JP.UTF-8" to a supported locale, or nil.
function M.normalize(lang)
  if type(lang) ~= "string" then
    return nil
  end
  local value = lang:lower():gsub("_", "-")
  local code = value:match("^(%a%a)")
  if code == "zh" then
    if value:find("-hant", 1, true) then
      return "zh-Hant"
    end
    if value:find("-hans", 1, true) then
      return "zh"
    end
    if value:match("^zh%-tw") or value:match("^zh%-hk") or value:match("^zh%-mo") then
      return "zh-Hant"
    end
    return "zh"
  end
  if code and LANGUAGE[code] then
    return code
  end
end

---Locale strings from the environment, most specific first. Replaceable in tests
---(v:lang is read-only).
function M._environment()
  return { vim.v.lang, vim.env.LANG }
end

---The effective locale: `locale` from setup(), else the environment (v:lang, $LANG), else "en".
function M.current()
  local opt = M.normalize(require("ai-polish.config").options.locale)
  if opt then
    return opt
  end
  for _, lang in ipairs(M._environment()) do
    local loc = M.normalize(lang)
    if loc then
      return loc
    end
  end
  return "en"
end

function M.language(loc)
  return LANGUAGE[M.normalize(loc) or M.current()]
end

---Localized label for a category or severity value; falls back to the value itself.
function M.label(key, loc)
  local t = LABELS[M.normalize(loc) or M.current()]
  return t and t[key] or key
end

return M
