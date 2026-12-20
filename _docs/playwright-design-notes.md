# playwright 設計メモ: 公式 playwright-cli スキルとの比較と今後の方針

- ステータス: 設計メモ（未実装の提案を含む）
- 日付: 2026-12-20
- 対象: `playwright/SKILL.md` / `playwright/scripts/pw.sh` / `playwright/references/*`

本リポジトリの `playwright` スキル（ハーネス版）と、`microsoft/playwright-cli` 公式スキル（2026-12-20 時点で観測した `main` 先頭コミット `9baf0b1` / 2026-12-10, Playwright `1.66.0-alpha-2026-12-10` 相当）を、**フロンティアモデル**と**それ以外のモデル**の 2 軸で客観的に比較し、現状の課題と改善方針を記録する。

## 結論サマリ（モデル層別の比較）

| 軸 | 結論 | 要点 |
|---|---|---|
| **フロンティアモデル** | 機能の上限を引き出すなら**公式**。安全な実運用と他スキル連携を保つなら**ハーネス**（ただし現状の陳腐化が足かせ） | 公式は最新機能をフルカバーし制約も少ない。一方、ハーネスは「賢くても踏み抜く環境事故」をコードで封じられるが、上流追従の遅れとラッパーの不整合がモデルの天井を下げている。 |
| **それ以外のモデル**<br>（軽量・中堅・旧世代） | **圧倒的にハーネス版の勝ち** | 公式は長すぎ・生すぎ・ガードレール不在で破綻しやすい。ハーネスの「1 コマンド完結＋12KB 自動カット＋危険操作の物理遮断」が成功率を大きく引き上げる。 |

設計思想としてはハーネス版に分がある（特に非フロンティアモデルと安全運用では代替しにくい）一方、上流の更新速度に対して保守コスト負けし始めているのが現状の弱みである。

## 構造・機能の比較表

| 観点 | ハーネス版 `playwright`（`9b787ff` 時点） | 公式 `playwright-cli`（`9baf0b1` 時点） |
|---|---|---|
| `SKILL.md` の規模 | 98 行 / 約 6.7 KB（基本ループとガードレールに集中） | 528 行 / 約 17.7 KB（全コマンド一覧を本文に展開） |
| 実行経路 | `<skill-dir>/scripts/pw.sh` 経由（318 行の Bash ラッパー） | `playwright-cli`（または `npx playwright cli`）を直接実行 |
| スナップショット取得 | `pw.sh` がファイルを読んで stdout に自動インライン展開（12KB 上限＋絞り込みヒント） | ファイルパスを返却。最新 CLI では小変更時に `### Snapshot changes since rN` の差分を直接出力（初回や大変更時は Read が必要） |
| セッション管理 | `-s=<name>` を強制注入（既定 `playwright`、`--session NAME` で切替）。並列衝突を防止 | 既定は共有の `default` セッション。必要時にモデル自身が `-s=<name>` を付ける前提 |
| 成果物の隔離と秘匿 | `PLAYWRIGHT_MCP_OUTPUT_DIR` を `${TMPDIR:-/tmp}/playwright-cli/<hash>` へ自動隔離（`umask 077` / `chmod 700` / symlink 拒否） | 既定で作業ディレクトリの `.playwright-cli/` に書き出し |
| 依存・ブラウザ導入 | インストール禁止。不足時はエラーで停止し、インストール手順を出さない | 未導入時は `npx playwright cli` 確認後、`npm install -g @playwright/cli@latest` を案内 |
| 起動デフォルト | headless 強制（`PW_HEADED=1` / `--headed` のみ有画面）、`--browser=chromium` を自動付与 | CLI 既定のまま（ブラウザや表示モードの強制ラッパーなし） |
| 障害復旧ガード | `is not open` には `open` 再実行を案内し `recover`（`kill-all`）へ誘導しない | `close-all` / `kill-all` を並列紹介（誤爆防止の機械的ガードなし） |
| 上流追従・機能網羅 | 手動同期のため遅延あり（欠落・旧構文が散見） | bot が週次レベルで CLI 本体と自動同期し最新機能を網羅 |
| 権限承認・OS 対応 | POSIX Bash 前提、インストール先依存の絶対パス呼び出し | `allowed-tools: Bash(playwright-cli:*) ...` を宣言。Windows (`cmd.exe` / PowerShell) もカバー |
| リポ内ポリシー整合 | `AGENTS.md`（PR コメント禁止）と整合。`pr-evidence` / `explain-video` / `slide-support` が `pw.sh` を前提とする | `gh pr comment ... --attach` を推奨しており本リポの運用規約と衝突 |

## フロンティアモデル視点の評価

### 公式が勝る点

1. **機能の上限と鮮度が高い**
   フロンティアモデルは、`playwright-tests` のデバッグ（`tw-XXXX` セッションへの attach）、`plan → generate → heal` のテスト生成フロー、WebMCP、Emulation、`show --annotate` による UI レビュー、`route --upstream` / `--body-file` などの高度な機能を自律的に使い分けられる。ハーネス版はこれらの記載が欠落または古く、モデルの引き出しを狭めている。
2. **長文 `SKILL.md` のコストが小さく、薄い抽象のほうがミスが少ない**
   17.7 KB の `SKILL.md` はフロンティアモデルには過大な負担にならず、必要なコマンドだけ拾える。また、`--help` やエラーから自己修正できるモデルにとっては、独自ラッパー（前置 `--session` の位置制約、`pw.sh -` 固有のクォート規則、絶対パス解決など）を挟まないほうが余計な手数が減る。
3. **上流の差分スナップショットにより、インライン化の優位が縮小しつつある**
   最新 CLI の `### Snapshot changes since rN` は、小変更のたびにファイル Read を挟む手間とトークン消費の両方を抑える設計になっており、旧 CLI 時代に痛かった 2 段階ツール呼び出しの弱点が緩和されている。

### それでもハーネス版が勝る点

モデルの推論能力が高くても防げない（または公式スキル自体が望ましくない方向へ誘導する）運用リスクを、`pw.sh` が決定的に封じている点は大きい。

1. **リポジトリ汚染と機密漏洩の防止**: 公式 `SKILL.md` には `PLAYWRIGHT_MCP_OUTPUT_DIR` 隔離の記載がなく、放っておくと `.playwright-cli/` がリポジトリ直下に生成される。`pw.sh` はワークスペース外のプライベートディレクトリ（`700` / `600`）へ隔離する。
2. **環境改変の禁止**: 公式は未導入時に `npm install -g` を指示するが、ハーネス版は環境変更をスキル責務外として遮断する。
3. **本リポ内スキル・規約との整合**: `pr-evidence/scripts/mark.sh` は `../../playwright/scripts/pw.sh` を直接呼び出し、`explain-video` も `pw.sh` を前提にしている。また公式の `gh pr comment --attach` 案内は `AGENTS.md` の「PR コメントにエビデンスを貼らない」規約と衝突する。
4. **現行 CLI（例: ローカル導入の `0.1.24`）での往復削減**: 差分スナップショットを持たないバージョンや初回遷移では、`pw.sh` のインライン展開がフロンティアモデルでもレイテンシ・ターン数を削減する。

## 非フロンティアモデル（軽量・中堅・旧世代）視点の評価

### ハーネス版が圧倒的に強い理由

1. **2 段階ループ（「実行 → パス認識 → Read」）による迷子を防ぐ**
   公式スキルでスナップショットがファイルパスのみ返る場面（初回・大変更・旧 CLI）では、非フロンティアモデルが「Read せず古い `ref` を使い続ける」「`snapshot` を連打する」「巨大ファイルを丸読みしてコンテキストを消費し尽くす」といった失敗を起こしやすい。`pw.sh` は **1 コマンド＝1 ツールコール**で完結させ、さらに 12 KB 超過時は自動カットのうえで `pw.sh find` / `--depth` / 部分スナップショットを出力末尾に案内する。
2. **情報密度とノイズ耐性の差（98 行 vs 528 行）**
   公式の 528 行には WebMCP、Windows エスケープ、CDP attach、PR 添付、テスト生成まで一括で載っており、軽量モデルでは基本ルールが埋もれやすい。ハーネス版の 98 行は日常操作の最小契約に絞られており指示追従率が高い。
3. **パニック時の暴走をエラー出力レベルで封じている**
   エラー時に `kill-all` で他セッションまで巻き込んだり、勝手に `npm install` を叩いたりする失敗を、`pw.sh` は stderr の誘導メッセージ自体を制御することで防いでいる（`is not open` には `recover` を出さない、`not found` にインストールヒントを出さない、など）。

### 軽量モデルが踏みやすいハーネス側の弱点

1. **絶対パス解決の失敗**: 「読んだ `SKILL.md` の隣の `scripts/pw.sh` を絶対パスで呼べ」を落とし、素の `pw.sh open ...` を実行して `command not found` を起こすケースがある。
2. **`references/*.md` の表記ブレによる脱線**: `references/` の大半が `playwright-cli ...` 表記のままであるため、軽量モデルが参照を読んだ直後に `pw.sh` を忘れて生コマンドへ切り替わってしまう（セッション固定・出力先隔離が外れる）。

## 現状の課題と技術的ギャップ（観測ベース）

2026-12-20 時点のコードと公式 `main`（`9baf0b1`）の突合で確認した具体的なギャップは次の 4 点。

1. **上流の差分スナップショットと `pw.sh` の噛み合わせ不良**
   - 最新 CLI の出力形式（`### Snapshot r1` / `### Snapshot r2` ＋ `### Snapshot changes since r1`）に対し、`pw.sh` の `drop_snapshot_link` は `^### Snapshot$` しかマッチしないため `### Snapshot rN` の空見出しが残る。
   - さらに `inline_snapshot` は差分セクションの有無を見ずに `[Snapshot](path)` から最大 12 KB の全量を毎回展開するため、上流のトークン削減機能を打ち消してしまう。
2. **`--json` 出力の破損**
   - `pw.sh` の `inline_snapshot` は `--json` 応答に含まれる `"file": "...yml"` も検出し、JSON 本文の末尾に Markdown 見出し＋YAML をそのまま追記する。結果として有効な JSON でなくなり `jq` 等へパイプできない（`playwright/tests/run.sh` のテスト 7a/7b でもそのまま許容されている）。
3. **上流機能・`references/` の陳腐化**
   - 欠落・旧仕様の例: `playwright-tests.md`、`element-attributes.md`、拡張版 `test-generation.md`（公式 16 KB 対 ハーネス 2.5 KB）、拡張版 `video-recording.md`（`--cursor` / `video-show-actions` 等の 9.6 KB 対 ハーネス 1.3 KB）、WebMCP、Emulation、`show --annotate` のワークフロー、`route` の新オプション（`--body-file` / `--abort` / `--resource-type` / `--allow-origin` / `--upstream`）、`tab-new --isolated-context`、`screenshot --omit-background`。
   - `playwright/references/commands.md` の `attach --cdp=chrome` は、公式の `attach --cdp=remote-debugging://chrome` と食い違っている。
4. **`references/` 内の矛盾と表記不統一**
   - `playwright/references/commands.md` に `### Installation`（`playwright-cli install` / `playwright-cli install-browser chromium`）が残っており、`SKILL.md` のインストール禁止規定と矛盾する。
   - `commands.md` 以外の 7 つの reference ファイル（`session-management.md` / `tracing.md` / `video-recording.md` 等）には「`pw.sh` 経由で実行する」注意書きがなく、すべて生 `playwright-cli` 前提の記述になっている。

## 改善方針（未実装の提案）

公式スキルへ丸ごと置き換えるのではなく、ハーネス版の強み（環境隔離・安全弁・非フロンティア耐性・他スキル契約）を残しつつ、フロンティアモデルの天井を下げている保守負債を解消する方向が現実的である。

1. **`pw.sh` の出力契約を上流の最新出力に合わせる**
   - `### Snapshot changes since rN` が出力されている場合は全量インライン展開を省略し、差分だけを通す（差分がない初回・大変更・旧 CLI 時のみ 12 KB 上限でインライン展開）。
   - `drop_snapshot_link` を `^### Snapshot( r[0-9]+)?$` に対応させる。
   - `--json` 指定時は JSON 本体を壊さない（インライン追記しない、または構造化出力の契約を明示的に分ける）。
2. **`references/` の同期と矛盾解消**
   - `commands.md` の `### Installation` を削除し、`attach` 等の旧構文を公式に合わせて更新する。
   - 不足している主要リファレンス（少なくとも `playwright-tests.md`、最新の `test-generation.md`、`Emulation` / `WebMCP` / `show --annotate` / `route` 新オプション）を取り込む。
   - `references/` 内で生 `playwright-cli` へ脱線しないよう、共通の冒頭注記を入れるか表記方針を統一する。
3. **保守コストを抑える責務分離の検討**
   - すべての CLI オプションを独自フォークで追い続けると再び陳腐化するため、ハーネス側が独自管理する範囲を「`pw.sh` の安全ガードレール＋最小 `SKILL.md`＋本リポ固有の制約」に明確化し、`references/` は公式からの定期同期（差分適用）しやすい構成へ寄せる。

## 参考画像

![公式 playwright-cli vs ハーネス playwright 比較インフォグラフィック](assets/playwright-official-vs-harness.png)

<details>
<summary>Generated by 🎨 Nano Banana (image-generator)</summary>

- 生成: `image-generator` サブエージェント（Nano Banana）により、`assets/kabeuchi-vs-grilling.png` のレイアウト・トーンに合わせて生成

</details>

## 参照

- 公式 `playwright-cli` スキル（`main`）: <https://github.com/microsoft/playwright-cli/blob/main/skills/playwright-cli/SKILL.md>
- 比較時点の公式コミット（2026-12-10, Playwright `1.66.0-alpha-2026-12-10`）: <https://github.com/microsoft/playwright-cli/blob/9baf0b19667cb368f5703707711b4c73a9203b85/skills/playwright-cli/SKILL.md>
- ハーネス版スキル本体: [../playwright/SKILL.md](../playwright/SKILL.md)
- ラッパースクリプト: [../playwright/scripts/pw.sh](../playwright/scripts/pw.sh)
- コマンドリファレンス: [../playwright/references/commands.md](../playwright/references/commands.md)
- モックテスト: [../playwright/tests/run.sh](../playwright/tests/run.sh)
- 依存スキル実装: [../pr-evidence/scripts/mark.sh](../pr-evidence/scripts/mark.sh) / [../explain-video/references/rendering.md](../explain-video/references/rendering.md)
- リポジトリ設計・規約: [architecture.md](architecture.md) / [../AGENTS.md](../AGENTS.md)
