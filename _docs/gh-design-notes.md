# gh 設計メモ: 素の gh (CLI) との比較と今後の方針

- ステータス: 設計メモ（未実装の提案を含む）
- 日付: 2026-12-20
- 対象: `gh/SKILL.md` / `gh/actions.json` / `gh/scripts/*`

本リポジトリの `gh` スキル（`9e28e9d` 時点: 54 アクション、`actions.json` 2,860 行 / 約 83 KB、スクリプト本体約 7,700 行・契約テスト込み約 16,500 行）と、素の `gh` CLI（2026-12-20 時点で確認した `gh version 2.103.3`）を、**フロンティアモデル**と**それ以外のモデル**の 2 軸で客観的に比較し、現状の課題と改善方針を記録する。

## 結論サマリ（モデル層別の比較）

| 軸 | 結論 | 要点 |
|---|---|---|
| **フロンティアモデル** | 通常の読み書き・調査は**素の `gh` CLI の圧勝**。<br>無人運用の権限境界と GraphQL・他スキル連携だけ **`gh` スキルの勝ち** | 素の `gh` なら 1 発の操作が 3〜4 ステップに膨らみ、CI 失敗ログ取得などの穴もある。一方で `merge`・任意 API・GHE の物理遮断と `review-threads` 系の複雑な GraphQL 操作には明確な価値がある。 |
| **それ以外のモデル**<br>（軽量・中堅・旧世代） | **引き分け〜条件付きで `gh` スキル有利**（`playwright` ほどの圧勝ではない） | 誤 `merge` 防止・巨大 diff 退避・GraphQL 隠蔽では `gh` スキルが強い。しかし呼び出し規約と 83 KB カタログが重く、軽量モデル自身がスキーマ違反で自爆しやすい。 |

[playwright 設計メモ](playwright-design-notes.md)のケースと決定的に違うのは、対象が「318 行の薄いラッパー対新興 CLI」ではなく、**「約 1.65 万行の Bash 製ローカル RPC ディスパッチャー対 LLM が事前学習で熟知している成熟 CLI」**である点にある。そのため、`playwright` よりもトレードオフがシビアに出る。

## 構造・機能の比較表

| 観点 | 素の `gh` CLI（`2.103.3`） | 本リポの `gh` スキル（`9e28e9d` 時点） |
|---|---|---|
| 規模・構成 | 単一バイナリ（事前学習済みで追加読込ゼロ） | `SKILL.md` 98 行 / 12.2 KB、`actions.json` 2,860 行 / 83.2 KB、Bash スクリプト約 7,700 行（テスト込み約 16,500 行） |
| 1 操作の手数 | 原則 1 ツールコール（例: `gh pr view 123`） | スキーマ確認 → 一時 JSON ファイル作成 → 単発 `gh.sh` 起動 → 結果確認（`pr.diff.read` 等はさらに `output_file` の Read と削除）で 3〜4 手 |
| 機能カバレッジ | 全サブコマンド + `gh api` + GraphQL + `gh run view --log-failed` + `gh release` + `gh search` + GHE 対応 | 固定 54 アクション（read 18 / write 20 / sensitive-write 16）。`merge`・任意 API・CI ログ閲覧・GHE は非対応 |
| 権限・安全境界 | allowlist すると `gh pr merge` / `gh api -X DELETE` / `gh auth token` 等まで通りやすい | `gh.sh` 1 本の allow で固定カタログ外（`merge`・任意 API・GHE・トークン取得）を物理遮断。ただし `grant` 自体は呼び出し側モデルの自己申告 |
| GraphQL 操作 | 一級サブコマンドがない領域は都度クエリとページネーションを手書き | `review-threads.{read,resolve,unresolve}`・`issue.dependencies.*`・`issue.subissues.*` を構造化アクション化 |
| 冪等性・出力保護 | 呼び出し側の工夫次第（巨大 `gh pr diff` の直接出力や二重 PR 作成の余地） | `pr.create` の既存 PR 検出（`already_applied`）、`pr.diff.read` のファイル退避、`pr.files.read` の 20 KB 境界分割、`sanitize_diag` によるトークンマスク |
| 下流スキル連携 | 出力形式がコマンドごとに異なりスクリプト連携が不安定 | 全アクションが統一 JSON エンベロープを返却。`review` / `pr-evidence` / `human-brief` の機械契約の土台になる |

## フロンティアモデル視点の評価

### 素の `gh` CLI が勝る点

1. **「手続き税」が重すぎる**
   `gh pr view` や `gh pr create` のような 1 発で終わる操作が、ドキュメント読込・スキーマ確認・JSON ファイル生成・単発ディスパッチャー起動（毎回 `gh auth status` 1 回と `jq` 十数回のフォークを伴う）・artifact 後片付けへと膨張する。フロンティアモデルほど、ターン数・待ち時間・トークン消費の割に合わなさが目立つ。
2. **「54 アクションの壁」が実務で詰まりを生む**
   開発フローで頻出する **CI 失敗ログの閲覧（`gh run view <id> --log-failed`）**、`gh search code`、`gh release`、`gh run rerun`、GitHub Enterprise ホスト対応が一切できない。`workflow-runs.list` すら run の `id` ではなく `run_number` しか返さない。フロンティアモデルなら `gh pr view --json ... --jq ...` や `gh api` で必要な項目だけ 1 発で抜ける場面でも、固定スキーマが遠回りになる。
3. **大規模 Bash ハーネスゆえの非対称性・保守コスト**
   `comments.create` や `issue.create` が `reference` 非対応で `UNKNOWN_FIELDS` になるなど、アクションごとの細かい仕様差を `gotchas.md` や `actions.json` で追うコストがかかる。

### それでも `gh` スキルが勝る点

1. **無人・自律エージェント運用におけるハードな安全境界**
   `permissions.allow` に `command(<link-dir>/gh/scripts/gh.sh)` を 1 本だけ許可する設計により、`gh pr merge`・任意 `gh api`・GHE 操作・認証トークン取得を物理的に実行不能にできる（[_docs/skill-distribution.md](skill-distribution.md) 参照）。
2. **素の `gh` にサブコマンドがない GraphQL 系の複雑操作**
   `review-threads.read`（508 行の全ページネーション＋単一スレッド絞り込み＋`isResolved` / `outdated` 統一）、`review-threads.resolve`、`issue.dependencies`、`issue.subissues` は、フロンティアモデルでも都度手書きすると漏れやミスが起きる領域であり、ハーネス化の恩恵が大きい。
3. **冪等性・秘匿性・下流スキルとの機械契約**
   `pr.create` の既存 PR 検出（`already_applied`）、`sanitize_diag` による PAT / `Authorization` ヘッダ自動マスク、`pr.diff.read` の自動ファイル退避、そして `review` / `pr-evidence` / `human-brief` と噛み合う統一 JSON エンベロープ契約は、素の `gh` だけでは安定再現しにくい。

## 非フロンティアモデル（軽量・中堅・旧世代）視点の評価

`playwright` ではハーネス版の圧勝だったが、`gh` では**恩恵と自爆リスクが拮抗**する。

### `gh` スキルが明確に助かる点

1. **被害半径の封じ込めとコンテキスト保護**
   誤 `merge` の物理遮断、巨大 `gh pr diff` の自動ファイル退避、JSON ファイル経由によるシェルクォート破壊の防止、`gh api` パス捏造の抑止が効く。
2. **GraphQL とページネーションを書かせずに済む**
   軽量モデルに `gh api graphql` で review threads や sub-issues を操作させると破綻率が高いが、固定アクションなら JSON 入力だけで完走できる。
3. **構造化されたエラーコード**
   `UNKNOWN_FIELDS` / `MISSING_REQUIRED_FIELD` / `GRANT_INSUFFICIENT` / `already_applied` / `unknown_outcome` が返るため、素の `gh` の自由形式エラーより状況を誤読しにくい。

### 軽量モデルが `gh` スキルで自爆しやすい点

1. **呼び出しプロトコルが厳格すぎて規約違反を連発する**
   「必要カテゴリだけ探す」「一時 JSON ファイルを別ターンで書く」「パイプ・リダイレクト・`bash` ラップ・環境変数前置を禁止し絶対パスで単発起動する」「権限レベルに合う `grant` を明示する」「`output_file` を後で削除する」という規約が多く、`UNKNOWN_FIELDS`・`INVALID_JSON`（本文改行のエスケープ崩れ）・`GRANT_INSUFFICIENT` の修正ループに入りやすい。
2. **83 KB の `actions.json` がコンテキスト爆弾になりやすい**
   `playwright/SKILL.md`（6.7 KB）は軽量モデル向けに削ぎ落とされていたが、`gh/SKILL.md`（12.2 KB）は仕様書並みに情報密度が高く、軽量モデルが `actions.json`（2,860 行）を丸読みするとコンテキストの大半を消費してしまう。
3. **単純操作での割に合わなさ**
   軽量モデルでも `gh pr view` や `gh issue view` 程度は事前学習で素直に叩けるため、単純な読み取りまで独自 JSON-RPC に乗せるオーバヘッドはコンテキスト予算の狭いモデルほど重く響く。

## 現状の課題と技術的ギャップ（観測ベース）

2026-12-20 時点のコード検査で確認した具体的なギャップは次の 4 点。

1. **CI 失敗ログの閲覧手段がない**
   - `gh/actions.json` に失敗ジョブのログを読むアクション（`gh run view <id> --log-failed` 相当）が存在しない。
   - `gh/scripts/actions/workflow-runs.list.sh` も `id` フィールドを返さず（`run_number` と `html_url` のみ）、後続のログ調査へ繋げられない。
2. **`bounded_read_output` が 1 アクションにしか適用されていない**
   - `gh/scripts/common/file.sh` に汎用的な出力境界ヘルパー `bounded_read_output` があるにもかかわらず、利用しているのは `gh/scripts/actions/pr.files.read.sh` の 1 箇所のみ（`pr.diff.read.sh` は `large_output` で毎回ファイル退避）。長大なスレッドやコメント一覧を返す他の read アクションは境界保護が未展開である。
3. **`review-threads` 系で共通 `call_graphql()` が上書きされている**
   - `gh/scripts/common/http.sh` にリトライ・バックオフ・サニタイズ付きの `call_graphql()` があるが、`review-threads.read.sh` / `resolve.sh` / `unresolve.sh` が冒頭で `call_graphql()` を独自定義（素の `gh api graphql ... 2>/dev/null`）で上書きしており、共通基盤が素通りしている。
4. **`grant` の境界と手続き税の構造的限界**
   - `grant`（`read` / `write` / `sensitive-write`）は呼び出し側モデルが JSON に書く自己申告であり、`pr.close` や `comments.delete` の物理的な権限強制ではない（真のハード境界は「カタログに存在しない操作は呼べない」点にある）。
   - 毎回の `gh auth status` 呼び出しと複数回の `jq` フォーク、および JSON ファイル経由の強制が、単純操作のレイテンシとターン数を押し上げている。

## 改善方針（未実装の提案）

用途に応じて次の 2 方向（または組み合わせ）が考えられる。

### 方針 A: 「自律・無人運用の安全弁＋下流スキル基盤」として磨く

`review` / `pr-evidence` / 無人エージェント運用を維持する場合の優先改善:

1. **実務の穴を塞ぐ**: `workflow-runs.list` に `id` を追加し、失敗ジョブのログをサイズ制限付きで読むアクション（`gh run view --log-failed` 相当）を追加する。
2. **共通基盤の歪みを直す**: `review-threads.{read,resolve,unresolve}.sh` の独自 `call_graphql()` 上書きを解消して `common/http.sh` へ統一し、`comments.read` / `review-comments.read` / `review-threads.read` 等にも `bounded_read_output` を展開する。
3. **軽量モデル向けのスキーマ探索コストを下げる**: 83 KB の `actions.json` を直接開かせず、よく使う主要アクション（PR/Issue の read・create・comment 等）の最小入力例を軽量なチートシートとして `references/` に切り出す。

### 方針 B: 責務をスリム化し、素の `gh` CLI と棲み分ける

日常の対話開発（特にフロンティアモデル）での手続き税を削る場合:

- 単純な読み取りや CI ログ調査は素の `gh`（read-only 運用や通常の承認下）に委ね、ハーネス側は**素の `gh` が弱い領域**（GraphQL 系の review threads / subissues / dependencies、冪等・添付・後確認を要する書き込み、無人実行の安全境界）に責務を絞る。

## 参考画像

![gh (CLI) vs gh スキル比較インフォグラフィック](assets/gh-cli-vs-gh-skill.png)

<details>
<summary>Generated by 🎨 Nano Banana (image-generator)</summary>

- 生成: `image-generator` サブエージェント（Nano Banana）により、`assets/kabeuchi-vs-grilling.png` のレイアウト・トーンに合わせて生成

</details>

## 参照

- スキル本体・カタログ: [../gh/SKILL.md](../gh/SKILL.md) / [../gh/actions.json](../gh/actions.json)
- ディスパッチャー・共通基盤: [../gh/scripts/gh.sh](../gh/scripts/gh.sh) / [../gh/scripts/common/http.sh](../gh/scripts/common/http.sh) / [../gh/scripts/common/auth.sh](../gh/scripts/common/auth.sh) / [../gh/scripts/common/file.sh](../gh/scripts/common/file.sh)
- 本文で言及した主要アクション: [../gh/scripts/actions/pr.create.sh](../gh/scripts/actions/pr.create.sh) / [../gh/scripts/actions/pr.diff.read.sh](../gh/scripts/actions/pr.diff.read.sh) / [../gh/scripts/actions/pr.files.read.sh](../gh/scripts/actions/pr.files.read.sh) / [../gh/scripts/actions/review-threads.read.sh](../gh/scripts/actions/review-threads.read.sh) / [../gh/scripts/actions/workflow-runs.list.sh](../gh/scripts/actions/workflow-runs.list.sh)
- 既知の挙動メモ: [../gh/references/gotchas.md](../gh/references/gotchas.md)
- 配布・権限境界・関連設計メモ: [skill-distribution.md](skill-distribution.md) / [playwright-design-notes.md](playwright-design-notes.md) / [architecture.md](architecture.md)
