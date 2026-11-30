# 投稿 API

GitHub Action の入力、出力、`permission` は `gh/actions.json` を正本とし、すべて [gh の直接呼び出し](../../gh/SKILL.md)で実行する。この文書にはレビュー固有の接続規則だけを置く。

## 取得

`pr.read` で対象と head の SHA を固定してから、差分と、重複を避けるために会話コメント、既存レビュー、レビューコメント、レビュースレッドを確認する。同じ原因、条件、影響を扱う既存の指摘は重複して投稿しない。

差分が揃っていれば `pr.files.read` で同じ差分を取り直さない。差分が欠けている場合やファイル単位の情報が必要な場合に取得する。head の特定には `pr.read` の `head.sha` を使い、`pr.commits.read` は履歴が判断に必要な場合に限る。投稿直前や Resolve 前後の鮮度確認には、それ以前の出力を流用しない。

## 投稿

- 本文は一時ファイルに保存し、`jq --rawfile` でペイロードを組み立てる。シェル引数には本文を埋め込まない。
- インライン指摘は `reviews.create` の `comments` にまとめる。差分行に付けられない指摘だけをレビュー本文に置く。
- `reviews.create` と再チェック返信は、`validate-review-payload.sh` に Action 名とペイロードのファイルパスを渡して検査する。検査が成功してから同じファイルを投稿に使う。
- 投稿直前と投稿後の確認は、`SKILL.md` の安全条件に従う。
- `reviews.create` が `ok` を返す前に、Action は対象 PR のエンドポイントからレビューを取得し直して、ID・URL・本文・レビュー状態・`commit_id`（指定時）を照合する。呼び出し側は envelope の `target.parent` と検証済みの `data` が意図した PR・本文・固定 SHA・`COMMENTED` に一致することを確認し、同じレビュー本体を `reviews.read` で取り直さない。インライン指摘を含む場合、Action はそれらの位置や `commit_id` を検証しないので、`review-comments.read` で別途確認する。

### インライン返信の呼び出し例

どちらの例も `reference`、`number`、`reply_to`、`body`、`grant: write` を明示する。`reference` には対象 PR から特定した URL、`reply_to` には `review-comments.read` で得た root の REST 数値 ID を渡す。本文は Markdown ファイルに保存し、`jq --rawfile` で読み込む。`grant` はユーザーの承認の代わりにしない。

`<gh-skill-dir>` と `<review-skill-dir>` は実際に読んだ各 `SKILL.md` のディレクトリ、`<scratch-dir>` はタスク専用の一時ディレクトリの絶対パスに置き換える。ペイロード生成、検査（必要な場合）、投稿は別々のツール呼び出しにし、投稿コマンドには `bash`、パイプ、リダイレクトを付けない。

通常のフィードバック返信は再チェック分類ではないため、`validate-review-payload.sh` を通さない。

```bash
# 通常のフィードバック返信（再チェック分類ではない）
jq -n --rawfile body "<scratch-dir>/reply.md" \
  --arg reference 'https://github.com/<owner>/<repo>/pull/<number>' \
  --argjson number <number> --argjson reply_to <root-comment-id> \
  '{reference: $reference, number: $number, reply_to: $reply_to, body: $body, grant: "write"}' > "<scratch-dir>/reply.json"

"<gh-skill-dir>/scripts/gh.sh" review-comments.reply "<scratch-dir>/reply.json"
```

再チェック分類返信はテンプレート検査があるため、`validate-review-payload.sh` を通してから投稿する。通常返信と再チェック返信で validator の要否が異なる。

```bash
# 再チェック分類返信（テンプレート検査あり）
jq -n --rawfile body "<scratch-dir>/recheck.md" \
  --arg reference 'https://github.com/<owner>/<repo>/pull/<number>' \
  --argjson number <number> --argjson reply_to <root-comment-id> \
  '{reference: $reference, number: $number, reply_to: $reply_to, body: $body, grant: "write"}' > "<scratch-dir>/recheck-reply.json"

"<review-skill-dir>/scripts/validate-review-payload.sh" review-comments.reply "<scratch-dir>/recheck-reply.json"

"<gh-skill-dir>/scripts/gh.sh" review-comments.reply "<scratch-dir>/recheck-reply.json"
```

投稿の出力から `status`、`.data.id`、`.data.html_url`、`error` を読む。整形が必要なら、取得済みの出力を別ステップで処理する。成功判定は `status` で行う。`unknown_outcome` に ID や URL が含まれていても、投稿後の検証が完了していないため成功として扱わない。

再チェック分類返信の `review-comments.reply` には `number`、`reply_to`（root の REST 数値 ID）、`body`、`grant` を渡す。Action の結果は次の意味で扱う。

- `ok`: root への返信を投稿し、再取得で ID・URL・PR 所属・本文・actor・`in_reply_to_id` を検証できた。
- `already_applied`: 同 body・同 actor・同 root（`in_reply_to_id == root`）の返信を確認した。新しく投稿せず、返された既存コメント ID を採用できる。
- `failed`: 処理に失敗した。分類 record として採用しない。
- `unknown_outcome`: 投稿の成否または投稿後の状態を検証できない。成功と数えず、同じ run で再試行しない。

baseline 入力（`baseline_comment_ids` 等）や thread 入力は渡さない。

## 再チェックの投稿と Resolve

再チェック返信、[recheck.md](recheck.md) の範囲での最新 head のレビュー、最終 LGTM はこの順序で行う。Resolve の対象・閉会コメント・前後確認の手順の正本は [recheck.md](recheck.md) の「明示指示による Resolve」と「Workflow コンテキストの自動 Resolve」であり、この文書は API 接続上の契約だけを置く。LGTM の投稿自体はスレッドを Resolve しない。

- 分類 record として採用できる `review-comments.reply` の結果は、`status=ok`（投稿成功）と exact-match dedup の `already_applied`（`classification_reply_id` は返されたコメント ID）だけである。`failed`、`unknown_outcome` は今回の record に加えず、retry もしない。
- `review-threads.resolve` は一件ずつ呼び、直後に `review-threads.read` で同じ対象を再取得して `resolved=true` を確認する。再取得に失敗した場合や状態が不明な場合は成功として扱わない。対象との一致確認の条件は recheck.md に従う。

## API 固有の注意

- インラインコメントの `position` はハンクをまたいで数える従来形式の差分位置であり、ハンクごとにリセットしない。
- 返信の `reply_to` には `review-comments.read` の REST 数値 ID を使う。`review-threads.read` の GraphQL ノード ID は使わない。
- 一時ファイルはワーキングディレクトリ内または `/tmp` のタスク専用の非公開ディレクトリに置き、不要になったら削除する。
