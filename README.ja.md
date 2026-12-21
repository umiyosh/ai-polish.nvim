[![CI](https://github.com/umiyosh/ai-polish.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/umiyosh/ai-polish.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](./LICENSE)
[![Neovim](https://img.shields.io/badge/Neovim-0.11%2B-57A143?logo=neovim&logoColor=white)](https://neovim.io)

# ai-polish.nvim

[English](README.md) | 日本語

**Neovim で書いた文章を Gemini にレビューしてもらい、直すかどうかは 1 件ずつ自分で決められます。**

Visual モードで選んだ範囲か、バッファ全体に対して `:AiPolish` を実行します。指摘された箇所には下線が引かれ、フローティングウィンドウに該当箇所、最大 3 つの修正案、その理由が 1 件ずつ表示されます。修正案を採用しない限り、本文はそのままです。

![デモ: バッファを校正し、AI Polish のポップアップで修正候補を採用する様子](docs/images/demo-ja.gif)

## 特徴

ai-polish.nvim は Gemini をレビュアーとして使います。文章をまるごと書き直させて新旧を見比べる、という手間はかかりません。

- 指摘は小さく分かれて届きます。Gemini には、直す範囲を最小限にすること、1 件に含める修正は 1 つだけにすること、段落ごと書き直さないことを指示しています。1 件ずつ、その場で判断できます。
- 反映するかどうかは自分で選びます。`a` で採用、`x` で却下、`]` / `[` で前後の候補へ。採用した修正は、1 件ごとに undo 1 回で元に戻せます。ポップアップで `u` を押すと、候補も一緒に戻ります。
- 校正の途中でも本文を編集できます。候補はバッファ上の位置に固定してあり、適用の直前に現在のテキストと照合します（[設計メモ](#設計メモ)）。
- 画面はバッファのまま。チャット画面やサイドウィンドウは開かず、ポップアップは指摘箇所のすぐそばに出ます。
- 知らないうちに大量のテキストが送られることはありません。サイズとコストを手元で概算し、大きなリクエストは確認を取ってから送ります（[長い文書の扱い](#長い文書の扱い)）。

## なぜ Gemini 3.8 Flash と Jev なのか

### Gemini 3.8 Flash

既定モデルに Gemini 3.8 Flash を選んだ理由は、日本語の文章を組み立てる力と応答速度の両方を満たすからです。

- **日本語の品質**: 評判どおり言語の構築能力が高く、特に日本語の生成に優れています。校正の指摘と置換候補がそのまま使える水準に達しています。
- **応答速度**: エディタの中で待たずに校正を回せる速さで応答します。

OpenAI のモデルも評価しましたが、この速度に届かず、校正文の品質も劣ったため採用しませんでした。

費用も十分に安く済みます。1 回の校正は約 ¥0.3 です。著者は書く文章のほぼすべてを校正にかけるヘビーユーザーで、1 日に約 70 回校正しますが、それでも月額は次の程度です。

- 現在の導入価格（2026 年末まで）: 約 ¥660 / 月
- 2027 年以降の標準価格: 約 ¥1,300 / 月

### Jev（任意）

Jev は、ごく短い応答時間で、妥当な文章評価と AI らしさの評価を返します。コストも十分に安いため、「もう一度校正にかける価値があるか」を確認する前段として採用しました。

同じ使い方で 1 日に約 90 回評価して、月額は約 $0.72 です。

## 要件

- Neovim 0.11 以上
- `curl`
- Gemini API キー（発行手順は [Gemini API キーの発行](docs/api-key.ja.md)）

他のプラグインは必要ありません。

## インストール

[lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "umiyosh/ai-polish.nvim",
  cmd = "AiPolish",
  keys = {
    { "<leader>ap", "<Plug>(ai-polish-selection)", mode = "x", desc = "Proofread selection" },
    { "<leader>ap", "<Plug>(ai-polish-buffer)", mode = "n", desc = "Proofread buffer" },
    { "<leader>ar", "<Plug>(ai-polish-review)", mode = "n", desc = "Review suggestions" },
  },
  opts = {},
}
```

`setup()` は省略でき、呼ばなければデフォルト設定で動きます。

### バージョンの指定と更新

リリースには `vMAJOR.MINOR.PATCH` 形式の Git タグを付けます。最新のバージョンと変更内容は [GitHub Releases](https://github.com/umiyosh/ai-polish.nvim/releases) に掲載しています。
上のインストール例は、lazy.nvim 全体のバージョン制約を設定していなければ、デフォルトブランチを追従します。リリース版を使うには、次のうち **1 つ**を追加してください。

| 設定 | 更新時の動作 |
| --- | --- |
| `version = "^0.5.0"` | おすすめ。0.5.x のリリースへ更新し、0.6.0 には進みません |
| `tag = "vX.Y.Z"` | 指定したバージョンに固定します（Releases から選びます） |
| `version = "*"` | 最新リリースへ更新します。minor・major の変更も含み、プレリリースのタグは除外します |
| `branch = "master", version = false` | リリースではなく開発中のコミットを追従します |

`:Lazy update ai-polish.nvim` で、指定範囲内のバージョンへ更新できます。`lazy-lock.json` をバージョン管理すると導入したコミットを再現でき、`:Lazy restore` で復元できます。詳細は lazy.nvim の [バージョン指定](https://lazy.folke.io/spec/versioning)・[lockfile](https://lazy.folke.io/usage/lockfile) の説明を参照してください。

[vim-plug](https://github.com/junegunn/vim-plug) では、既存の `plug#begin()` / `plug#end()` 内でタグを指定します。ワイルドカードを使うと、合うタグのうち最も新しいもの（この例では 0.5.x の最新）が入り、`:PlugUpdate` でより新しいものへ進みます。

```vim
Plug 'umiyosh/ai-polish.nvim', { 'tag': 'v0.5.*' }
```

vim-plug を使う場合も **Neovim 0.11 以上**が必要です。Vim 本体には対応していません。
1.0 未満の間は、同じ minor 系列の patch 更新では互換性を保ち、新しい minor 系列では互換性のない変更を含む場合があります。更新前にリリースノートを確認してください。メンテナー向けの公開手順は [Releasing](docs/releasing.md) に記載しています。

## API キーの設定

キーは次の順に探します。

1. `setup({ api_key = ... })` に渡した文字列、または文字列を返す関数
2. 環境変数 `GEMINI_API_KEY`
3. 環境変数 `GOOGLE_API_KEY`

設定ファイルにキーを直接書くのは避けてください。シェルの環境変数に入れるか、パスワードマネージャから関数で読み出すのがおすすめです。関数を渡した場合、呼ばれるのは初めて使うときで、結果は次に `setup()` を呼ぶまでキャッシュされます。失敗したときや空文字が返ったときは、次回もう一度呼ばれます。なお、空文字で export された環境変数は未設定として扱います。

```sh
# ~/.zshrc など
export GEMINI_API_KEY="..."
```

```lua
-- macOS キーチェーンから読む例
opts = {
  api_key = function()
    return vim.trim(vim.fn.system({ "security", "find-generic-password", "-s", "gemini-api-key", "-w" }))
  end,
}
```

```lua
-- 1Password CLI から読む例
api_key = function()
  return vim.trim(vim.fn.system({ "op", "read", "op://Private/Gemini/credential" }))
end
```

キーは `x-goog-api-key` ヘッダに載せて送ります。curl へはパーミッション 0600 の一時ファイル経由で渡すため、`ps` で見えるコマンドラインにキーは出ません。

curl が入っているか、キーが設定されているかは `:checkhealth ai-polish` で確認できます。

> [!IMPORTANT]
> 校正する文章は Google の Gemini API に送信されます。無料枠のキーでは、送った内容が Google のプロダクト改善に使われます（[利用規約](https://ai.google.dev/gemini-api/terms)）。機密文書を扱うなら有料枠のキーを使ってください。

## 使い方

| コマンド | 動作 |
| --- | --- |
| `:AiPolish` | バッファ全体を校正 |
| `:'<,'>AiPolish` | Visual モードの選択範囲を校正（文字単位の `v` 選択も範囲どおりに扱います） |
| `:AiPolish review` | 残っている候補のポップアップを開き直す（カーソル以降にある最初の候補から） |
| `:AiPolish cancel` | 実行中のリクエストを中止 |
| `:AiPolish clear` | 候補とハイライトをすべて消去 |

対象を明示したいときは `:AiPolish buffer` / `:AiPolish selection` と書くこともできます。

### ポップアップのキー

ポップアップが開くとフォーカスはそちらへ移ります。以下のキーが効くのはポップアップの中だけです。

| キー | 動作 |
| --- | --- |
| `a` / `<CR>` | カーソル行の修正案を採用（開いた時点でカーソルは第 1 案の行にあります） |
| `1` `2` `3` | その番号の修正案を採用 |
| `x` | 却下 |
| `]` / `[` | 次 / 前の候補 |
| `A` | 残りの候補をすべて第 1 案で採用（undo 1 回で戻せます） |
| `X` | 残りの候補をすべて却下 |
| `u` | 直前の採用を取り消す。本文を戻し、候補も選んでいた案にカーソルを置いて戻します |
| `<C-r>` | 取り消した採用をやり直す |
| `S` | この校正で控えている書き言葉への書き換え（日本語）を、Jev の書き言葉の下線と一緒に出す。もう一度押すと隠す。校正の結果によらず、いつでも押せる。書き換える所が無いときは `書き言葉にする所はありません` と知らせる。新しい校正は隠した状態で始まる |
| `q` / `<Esc>` | 閉じる。候補は残るので `:AiPolish review` で再開できます |

ポップアップの中で `:AiPolish` を実行すると、レビュー中の文章をもう一度校正します。`:AiPolish review` は、その文章のレビューを開き直します。

ポップアップを閉じてバッファを編集しても問題ありません。編集で内容が変わった箇所の候補は、誤って適用されないよう自動的に外れます。

### 状態の表示

| 状態 | 表示 |
| --- | --- |
| 処理中 | エディター右下のフローティングウィンドウにスピナー（`⠋ AI Polish: proofreading 2/5 · 3 received…`）を表示します。スクロールや本文の装飾に影響されず、入力フォーカスも奪いません |
| 提案の受信中 | Gemini の答えは届いた分から読みます。1件目の提案が届いた時点でポップアップを開き、後の提案は本文の順に一覧へ加わります。答えが終わるまで件数は `1/3…` と表示します。受信中も採用・却下できます。届いた分をすべて処理するとポップアップは閉じ、次の提案が届くと開き直します |
| 完了 | 件数を通知します。控えている書き言葉への書き換えは別に数えます（`2 suggestion(s) · 3 written-style rewrite(s) held (S shows them)`）。場所を特定できなかった指摘と、Gemini が頼んだ形で書かなかった指摘（項目が欠けた、決まっていない種類など）は表示せず、末尾に数を出します（`(1 unlocatable, 1 unreadable ignored)`）。挿入モード中などでポップアップを開けなかったときは `:AiPolish review` を案内します |
| 指摘なし | Kotobae と同じく、指摘が無くてもポップアップを開き、見出しに `問題なし` と出します。`S` もそのまま押せます。控えている書き言葉への書き換えがあれば見出しに件数を出します（`問題なし · 書き言葉にするなら +2件`）。`no issues found` も通知します。校正が失敗したときは開きません |
| 誤りの気配 | Jev が不自然さを1より上と評価したのに印を付けなかったときは、`error suspected (unnaturalness 2) — Gemini is locating it` を通知します。Gemini の最初の提案が届くまで、スピナーは `error suspected · Gemini locating it…` と表示します |
| エラー | HTTP ステータス、API のエラー文、安全性ブロックの理由を `vim.notify` の ERROR で表示 |
| 一部失敗 | 分割送信の一部が失敗したときや、答えが途中で止まったときは WARN を出します。届いた分の候補はそのまま残ります |
| キャンセル | `:AiPolish cancel`、または確認ダイアログで Cancel |

ステータスラインに出したいときは `require("ai-polish").status()` を使ってください。返り値はアイドル時が空文字、処理中が `AI Polish 2/5`、候補が残っているときが `AI Polish: 3` です（書き言葉への書き換えを 2 件控えているときは `AI Polish: 3 (+2)`）。

```lua
-- lualine の例
sections = { lualine_x = { function() return require("ai-polish").status() end } }
```

### 表示言語

ポップアップに出る分類・重要度の名前と、Gemini が書く指摘理由の言語は `locale`（`en` / `ja` / `zh-Hans` / `zh-Hant`。`zh` は簡体字の別名）で決まります。
`locale` を指定しなければ `v:lang` / `$LANG` から判定し、判定できないときは英語になります。
修正案そのものは常に本文と同じ言語です。キー操作の案内だけは英語で表示されます。

本文が日本語のときは、[Kotobae](https://github.com/umiyosh/kotobae) で調整した次の指示も Gemini に渡します。

- 誤字・誤変換・助詞の誤り、文法の崩れ（言いかけて言い直した形を含む）、言いよどみ（えっと・あの）、音声入力の聞き違い、常体と敬体の混在は、必ず直す。
- 書き手の文体を認める。話し言葉やくだけた言い回しは誤りとせず、書き言葉への書き換え（並んでて → 並んでいて、めっちゃ → とても）は控える。ポップアップの見出しに件数（`書き言葉にするなら +3件`）を出し、`S` で出す。かぎかっこの中の会話文は書き換えない。誤り・言いよどみ・文体の混在の直しは控えない。
- 製品名・バージョン・日付は書かれたとおりに扱う。音声入力の聞き違いで別の語になった英語の名前（タオリ → Tauri）は、文脈から明らかなら英字に直す。
- そろっている文末の文体（常体・敬体）を保つ。
- 意味の取れない音声入力の断片は、語を推測せず削除する。
- 文末の述語の書き換えは1件にまとめる。
- 繰り返し文字（よよよよ）は、書き換えとは別に、それだけを直す。
- 答えを短くする。

英語・中国語の文章のプロンプトは変わりません。

## 長い文書の扱い

- 送信前に、サイズとコストをローカルで概算します。見積もりのために countTokens などの API は呼ばないので、承認する前に本文が外へ出ることはありません。
- 次のどれかを超えると `confirm()` ダイアログが出て、承認したときだけ送信します。
  - 文字数 `guard.confirm_chars`（既定 12,000）
  - 推定コスト `guard.confirm_cost_usd`（既定 $0.05）
  - リクエスト数 `guard.confirm_requests`（既定 4）
- `guard.max_chars`（既定 400,000 文字）を超えると送信せず、範囲を絞るよう案内します。
- `chunk.max_chars`（既定 6,000 文字）より長い文章は分割して送ります。区切り位置は段落 → 行 → 文末（`。` `．` など）→ 読点 → 空白の順に探し、リクエストは `chunk.concurrency`（既定 2）件ずつ並列に送ります。1 リクエストの出力が大きくなりすぎると JSON が途中で切れ（MAX_TOKENS）、指摘の精度も落ちるためです。

トークン数は ASCII なら 4 文字で約 1 トークン、日本語などそれ以外は 1 文字で約 1 トークンとして数えます。出力側は、入力の 6 割に固定のオーバーヘッドを足して見積もります。どちらも多めに出る目安で、実際の請求額とは一致しません。単価は `pricing` で上書きできます。

## Jevによる文章評価（任意）

Geminiで校正する前に、Jevで「もう一度校正にかける価値があるか」を確認できます。Jevキーを設定しなければ、評価パネルや設定催促は出ず、従来のGemini校正だけを使えます。

キーはローカルの環境変数 `TYPESAFE_API_KEY`、または `evaluation.api_key`（文字列／キーを返す関数）で設定してください。設定ファイルにキーを直接書いてコミットしないでください。関数は明示的なJev操作かhealth確認のときに呼び、取得できた値だけを次の `setup()` まで保持します。

```lua
-- 既存の lazy.nvim の keys に追加する例です。既定のキー割り当てではありません。
{ "<leader>ae", "<Plug>(ai-polish-evaluate)", mode = { "n", "x" }, desc = "文章評価" },
{ "<leader>at", "<Plug>(ai-polish-evaluation-toggle)", mode = { "n", "x" }, desc = "評価パネルの表示切替" },
-- 既存の <leader>ap などの校正キーはそのまま使います。
```

| 操作 | 動作 |
| --- | --- |
| `:AiPolish evaluate` | 前回の対象を評価。対象がない初回だけ全文 |
| Visualモードの評価キー／`:'<,'>AiPolish evaluate` | 選んだ範囲を評価。矩形選択は送信せず案内 |
| `:AiPolish evaluate buffer` | 対象を明示的に全文へ戻す |
| `:AiPolish toggle` | タブごとにパネルを表示／非表示。通信なし |
| `:AiPolish polish` | 保持している範囲の現在の文章をGeminiで校正 |
| `:AiPolish details` | 不自然さの局所的な根拠・評価範囲と、AIらしさの確率分布・確かさ。通信なし。q/Escで閉じ、j/kでスクロール |
| `:AiPolish cancel`／`clear` | 実行中の評価を中止。clearは対象と結果も消去 |

右下の30セル幅のパネルに、不自然さとAIらしさを2段で表示します。バーが多いほど問題が強いという意味です。AIらしさは機械的・定型的な文体の目安で、AIが書いた確率ではありません。確かさも、正しさの保証ではありません。

**Jevへの送信は評価操作をしたときだけです。** 入力・貼り付け・保存・校正候補の採用／却下・表示切替では通信しません。本文が変わると「前回」と再評価の操作を表示します。選択した範囲は修正後も追跡し、通常モードの評価キーでも同じ範囲を評価します。範囲が消えた場合は、全文へ広げず選び直しを案内します。

```lua
evaluation = {
  enabled = true,               -- falseならJevのUIを非表示
  api_key = nil,                -- nilなら $TYPESAFE_API_KEY
  model = "jev-latest",
  timeout_ms = 20000,
  max_chars = 12000,            -- Unicode文字数。超過時は送信しない
  language = "auto",            -- 本文の言語ヒント: auto/en/ja/zh-Hans/zh-Hant
  panel_width = 30,             -- 30〜60。60なら収まる場合に横並び
  uncertainty_threshold = 0.5,  -- 「判定に迷い」の表示基準。精度の保証値ではない
  marks = {                     -- Gemini の回答中に先に引く下線（日本語）
    enabled = true,
    threshold = 0.6,            -- 文節に直す箇所があるという Jev の確率
    max_requests = 20,          -- 1回の校正あたり。超えた後ろの部分には下線を引かない
    in_flight = 16,
  },
},
```

対象文章は[TypeSafeのAPI](https://docs.typesafe.ai/api)に送ります。[Kotobae #41](https://github.com/umiyosh/kotobae/pull/41)・[#44](https://github.com/umiyosh/kotobae/pull/44)に合わせ、不自然さは文と短い句ごとのNoulを集計し、AIらしさは全文Scoreで評価します。日本語では反復する仮名の文字参照と限定的な主述のねじれ規則も使います。中国語は句読点で句を分け、文字体系を変換せず、日本語固有の規則は使いません。中国語・英語の閾値は未較正です。

短文は1リクエスト。長文は60問ごと、最大4並列・16リクエストに制限します。不自然さの局所判定は上限までで、未評価部分が残る場合は「一部のみ」と評価文数／省略句数を表示します。上限は `evaluation.max_chars` と `guard.max_chars` の小さい方。`guard.confirm_chars` または `guard.confirm_requests` を超える場合は予定リクエスト数を示して確認します。12,000文字はクライアント側の制限です。自動再試行は行わず、1バッチでも失敗した場合は評価全体を失敗とします。Geminiの既存の制限・再試行はそのままです。

API未設定と認証エラーは区別します。パネルを隠しても送信済みの処理は継続しますが、応答で勝手に開きません。校正ポップアップと重なるときは一時的に隠し、Geminiの進捗表示は上に配置します。前回値も文字を薄くせず表示します。

### 不自然さの段階と「問題なし」（日本語）

日本語の不自然さの段階は、[Kotobae](https://github.com/umiyosh/kotobae) と同じ方法で決めます。
- **求め方:** 上の局所判定と並行して、文節ごとに「直す箇所があるか」を2つの物差しで聞きます。1つは書き手の文体を認めて誤りだけを見る物差し、もう1つは書き言葉に整える物差しです。段階は直す所の多さで、1はほとんど直す所がない状態です。2〜5は、誤りの段階と書き直しの段階の大きい方です。書き直しの段階は、Jev が正しい文章にも付ける印を差し引いた残りの文節の割合で決めます。書き言葉の段階は、書き言葉で表示するときのために持っておきます。
- **費用:** リクエストが1本でも失敗すると評価全体を失敗にします。3,000字で、Jev へのリクエストが今より30本ほど増えます。
- **精度:** Kotobae の正解付きの文章（fresh）では、正解との一致（QWK）が 0.655 でした。局所判定だけの段階は 0.620 でした。正しい文章を3以上と判定したものはありませんでした。

校正を始めると、この評価も Gemini と同時に始めます。Jev の段階が1で、先に引く下線が0件で、まだ何も表示していないときは、すぐに `問題なし` のポップアップを開き、`no issues found` と知らせます。Gemini の提案はそのまま預かります。ただし誤字・文法の直しが届いたら、Kotobae と同じく、預かっていた提案と合わせてすぐに出します。書き言葉への書き換えは届いた順にレビューへ入るので、その間も `S` で出せます。同じ校正をもう一度実行すると（たとえば `:AiPolish` に割り当てたキー）、Kotobae の C と同じく預かった提案を出します。通知には、あなたが割り当てたキーを表示します。`:AiPolish review` でも出せます。その間に本文を編集していたときは、新しく校正します。Jev の段階が1より上なのに先に引く下線が0件のときは、Gemini を待つ理由を1回だけ知らせます。Jev は直す所がありそうだと評価したが場所はまだ分からないので、Gemini が探している、という知らせです（Kotobae の「文章に誤りの気配あり」）。

### 先に引く下線（日本語）

Jev の鍵が確認なしで使えるとき、日本語の校正では Gemini と同時に Jev にも、直す箇所がある文節を聞きます（文節ごとに1問。区切りは同梱の budoux.lua）。0.5秒ほどで、Jev が印を付けた所に赤い波線（`AiPolishTentative`）が出ます。Gemini の提案より数秒早く出ます。下線は編集に合わせて動き、送った後に編集した文章への答えは捨てます。Gemini の提案が届くと下線は提案に置き換わり、取り消すと消えます。明示的な評価（`:AiPolish evaluate`）でも同じ下線を出し、次の校正・評価か `:AiPolish clear` まで残します。自動の評価では聞きません。書き手の文体（話し言葉やくだけた言い回し）は印の対象にしません。校正では書き言葉の物差しでも聞き、`S` で書き言葉への書き換えを出している間は、その印を誤りの印の代わりに出します。3,000字でおよそ4リクエストです。`evaluation.marks.max_requests` で1回の校正あたりの上限を決め、Gemini の確認とは別に、確認なしで送ります。評価のバッチと違い、印のリクエストは 429/529 のとき1回だけ再試行し、失敗してもそのリクエストの下線が出ないだけです。`evaluation.marks.enabled = false` で止められます。

[設計・検証記録](docs/jev.md)も参照できます。`nvim -u scripts/jev-demo.lua` で通信なしのUIデモを開けます。デモの値は表示例です。個人のキー割り当てやインストール済みプラグインを自動変更しません。

## 設定

既定値は次のとおりです。

```lua
require("ai-polish").setup({
  api_key = nil,                 -- string | fun(): string。nil なら $GEMINI_API_KEY / $GOOGLE_API_KEY
  model = "gemini-3.8-flash",
  endpoint = "https://generativelanguage.googleapis.com/v1beta",
  thinking_level = "low",        -- "low" | "medium" | "high" | nil（モデル既定）
  temperature = nil,
  timeout_ms = 120000,
  locale = nil,                  -- "en" | "ja" | "zh" | "zh-Hans" | "zh-Hant"。nil なら v:lang から判定し、判定できなければ "en"
  instructions = nil,            -- 追加指示（表記ルール、用語集など）

  chunk = { max_chars = 6000, concurrency = 2 },
  guard = {
    confirm_chars = 12000,
    confirm_cost_usd = 0.05,
    confirm_requests = 4,
    max_chars = 400000,
  },

  -- 見積もり用の単価（USD / 1M tokens）
  pricing = {
    ["gemini-3.8-flash"] = { input_per_mtok = 1.50, output_per_mtok = 7.50 },
    -- ...
  },
  default_pricing = { input_per_mtok = 1.50, output_per_mtok = 9.00 },

  ui = { border = "rounded", max_width = 80, winblend = 0 }, -- winblend: ポップアップの透過度（0-100）

  -- ポップアップ内のキー。false で無効化
  keymaps = {
    accept = "a", reject = "x", next = "]", prev = "[",
    accept_all = "A", reject_all = "X", close = "q",
    undo = "u", redo = "<C-r>", written = "S",
  },
})
```

設定例です。

```lua
require("ai-polish").setup({
  model = "gemini-3.5-flash-lite", -- 安価なモデルに切り替える
  locale = "ja",
  instructions = [[
- 「行う」「おこなう」は「行う」に統一する
- 英単語と日本語の間に半角スペースを入れない
]],
  guard = { confirm_chars = 30000, confirm_cost_usd = 0.2 },
  keymaps = { next = "n", prev = "p" },
})
```

`pricing` の既定値には gemini-3.8-flash の標準単価（2027 年 1 月以降の価格）を入れています。2026 年末までの導入価格（$0.75 / $3.75）より高いので、見積もりは多めに出ます。

### ハイライト

どのグループも `default = true` でリンクしているので、カラースキーム側で上書きできます。

| グループ | 既定のリンク先 |
| --- | --- |
| `AiPolishCritical` / `AiPolishWarning` / `AiPolishSuggestion` / `AiPolishInfo` | `DiagnosticUnderline{Error,Warn,Info,Hint}` |
| `AiPolishCurrent` | `Visual` |
| `AiPolishDelete` / `AiPolishAdd` | `DiffDelete` / `DiffAdd` |
| `AiPolishTitle` / `AiPolishHint` | `Title` / `Comment` |
| `AiPolishProgress` | `DiagnosticVirtualTextInfo` |

## 設計メモ

- **位置の特定**: モデルに offset は返させません。返させるのは、原文から完全一致で抜き出した `before` と、前後の文脈 `context_before` / `context_after` です。プラグインは `before` の出現箇所をすべて探し、文脈がいちばん長く一致する箇所を選びます。いちばん長く一致する箇所が 2 つあるときは捨てます。見つからなかった候補や、他の候補と重なる候補は捨てます。 日本語の文章は、文節ごとに番号（〔1〕、〔2〕、…。区切りは同梱の budoux.lua）を付けて送ります。モデルは修正する文節の番号と `before` を返し、前後の文脈は書きません。`before` がその文節の中にない候補は捨てます。誤字の提案が、変わらない文字を挟んで 2 つ以上の文節を書き換えているとき（モデルが隣の文節の言い回しの変更を誤字の修正に混ぜることがあります）は、文節ごとの提案に分けて表示し、誤字だけを採用できるようにします。ただし、候補のどれかがその文節を変えないときと、2つの候補がその文節を同じ文字に変えるとき（候補の番号ごとに元の候補全体と同じ結果になるように）と、文節どうしで文字を入れ替えているとき（2語の入れ替え）は、1件のままにします。長い日本語の文章で、モデルの出力が4割ほど減りました。`before` が指定の文節の中で離れて 2 回出るときも捨てます。どの提案も送信したときの本文で位置を決め、待っている間の編集に合わせて動かします。その提案の文字を編集した場合は捨て、同じ文字の別の箇所へは移しません。
- **重要度**: モデルに選ばせず、分類から決めます。誤字・文法・句読点は警告、表現・明瞭さ・一貫性は提案です。
- **位置の追跡**: 候補は extmark としてバッファに固定します。別の候補を採用したり手で編集したりして位置がずれても、extmark がついていきます。適用する直前には固定範囲の現在のテキストを `before` と照合し、食い違っていれば適用しません。
- **応答形式**: Gemini の構造化出力（`responseMimeType: application/json` + `responseJsonSchema`）を使います。`promptFeedback.blockReason` や `finishReason`（SAFETY / MAX_TOKENS など）が返ってきた場合はエラー扱いです。
- **リトライ**: 429、5xx、ネットワークエラーのときは 1 秒後、2 秒後と最大 2 回まで再試行します。タイムアウトした場合は再試行しません。

## 開発

```sh
make test       # plenary.nvim の busted でテスト（初回は .tests/ に plenary を clone）
make lint       # luacheck
make fmt        # stylua で整形
make fmt-check  # 整形差分チェック
make check      # lint + fmt-check + test
```

手元の plenary を使うなら `PLENARY_DIR=/path/to/plenary.nvim make test` を実行してください。

CI（GitHub Actions）では、push と pull request のたびに次のジョブが走ります。

- test: Neovim v0.11.0 と stable のマトリクス
- lint: luacheck
- format: stylua `--check`

## License

MIT

[budoux.lua](https://github.com/delphinus/budoux.lua)（Google BudouX の Lua 移植）を Apache License 2.0 のもとで同梱しています。`lua/ai-polish/vendor/budoux/` を参照してください。
