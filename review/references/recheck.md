# 再チェック手順

この文書は再チェック・LGTM・Resolve の規則の正本である。`SKILL.md` の安全条件はこの文書への参照に留め、[posting-api.md](posting-api.md) と workflow 側の SKILL も手順や対象判定を再記述せずこの文書を参照する。したがってこの規則の全文修正はこのファイル 1 つにのみ行う。

## 決定的なスナップショットと責任境界

Review skill は元 finding の再評価、分類理由、最新 head のレビュー、LGTM 可否、ラウンド制御を担当する。取得・投稿・mutation は `gh` Action が担当し、分類や LGTM policy を Action に実装しない。判定用の `recheck-state.sh` は、ネットワーク・時刻・永続 state に依存しない `recheck-state.py` を実行する。

[gh の直接呼び出し](../../gh/SKILL.md)で取得に成功したデータから、操作ごとの入力 JSON を作り、タスク専用の非公開一時ディレクトリに書く。取得失敗を空のスナップショットに置き換えない。`<review-skill-dir>` は実際に読んだ `SKILL.md` のディレクトリ、`<scratch-dir>` は一時ディレクトリの絶対パスに置き換える。ヘルパーはパイプやリダイレクトを付けずに単体で起動し、結果は別に読む。

```bash
"<review-skill-dir>/scripts/recheck-state.sh" "<scratch-dir>/recheck-input.json"
```

helper の入力は次の操作を持つ JSON である。

- `parse`: current output template の direct reply の strict header だけを `Resolved`、`Partial`、`Unresolved`、`Unknown` として認識する。
- `reconcile`: `review-threads.read` の出力を正規化し、thread ごとの root、tail、コメント一覧を持つ canonical snapshot を返す。`threads` 0 件（インライン指摘を投稿しなかった初回レビューなど）は正常値として `threads: []` を返し、`stop` にしない。ID 欠落・重複、root が一意でない、直接 root への返信でない、pagination が不完全な場合は `stop` になる。REST との相互照合は行わない。canonical snapshot は pagination を保持しないため `gate` は読み取りの完全性を再検証しない。読み取りの完全性は、`review-threads.read` が全ページ取得後に `threads_complete` / `comments_complete` を true で返すことが担保する。
- `plan`: 対象 thread の root が自分の指摘か、未 Resolve か、同じ分類の返信が既に tail にあるか（同 actor・同 root・同分類 = plan レベルの dedup）を判定し、`reuse`（投稿不要）か `post`（投稿する）を返す。対象の特定に失敗した場合は `stop` になる。
- `gate`: 必須の `snapshot`、`reviewer_login` と元 Blocker の分類返信 `records` を照合し、最新 head の `full_review` 結果から LGTM 可否を判定する。`threads` 0 件の snapshot（自分の root が存在しない）では、本人確認の anchor として `prior_review` を必須で受け取る。入力不備・対象不一致は `stop`、判定結果は `lgtm_eligible` か `blocked` を返す。`lgtm_eligible` は `head_sha` / `root_count` / `record_count` を返し、`threads` 0 件の場合は本人確認に使った `prior_review_id` も返す。

各 record は実行中だけ次を保持する。ヘルパーへの受け渡しに使う一時 JSON は、完了時も停止時も削除し、次の run へ持ち越さない。

```text
thread_id, root_comment_id, reviewer_login, classification,
classification_reply_id, verification_head_sha
```

`verification_head_sha` はその分類返信を再評価した時点の head SHA である。edit history や snapshot checkpoint は使わない。

## 対象と初期スナップショット

- 明示的に再チェックを依頼された場合だけ実行する。初回レビューを Round 1、再チェックを Round 2、Round 3 と数え、通常は最大 3 ラウンドまで行う。Round 3 を終えても Blocker が残る場合は追加で投稿せず、Draft のまま報告する。
- workflow コンテキストで polish が明示指定された場合だけ、通常の 3 ラウンドとは別に最大 2 回の polish 再チェックを行える。polish のラウンド番号は `4/5`、`5/5` とし、通常ラウンドの番号を消費しない。委譲文には `round_kind=polish` と `polish_round=<1|2>` を含め、レビュー本文の監査情報にも同じ値を記録する。polish の対象選定と、Blocker が出た場合に停止するかは委譲元の workflow が決め、この文書はラウンド計数だけを定める。
- `pr.read` で対象の repository、PR 番号、開始時の head SHA を固定し、`review-threads.read` は全ページ取得する。途中で head が変わった場合は、そのスナップショットを最新 head として扱わず、再取得した head を対象に確認をやり直す。
- 再分類の候補は、初期取得時に `resolved == false` で、同じ PR の同じレビュースレッドにある次のすべてを満たす root comment だけとする。ここで `reviewer_login` は API の `user.login` を正規化した値である。
  1. `in_reply_to_id == null` の root である。
  2. `review-threads.read` の `database_id` と `review-comments.read` の数値 ID が一致する。
  3. root の `reviewer_login` が今回のレビュアー自身である。
  4. ユーザー判断待ちの議論ではなく、今回再チェックする自分の指摘である。
- Resolve 済みのスレッド、他者の root comment、別の会話、ユーザー判断待ちの議論、root を一意に特定できないものは候補にしない。対象の組 `(thread_id, root_comment_id, reviewer_login, classification_reply_id)` は今回の実行中だけ扱い、永続状態には保存しない。

## 判定と返信

元のコメントから発生条件、原因、問題となる挙動、影響を再構成し、現在も同じ失敗経路に到達するかを確認する。テストを追加しただけでは、解消の根拠としない。

- **Resolved**: 元の失敗条件が閉じ、同じ原因から問題となる挙動へ到達しない。
- **Partial**: 一部の条件は閉じたが、元コメントの別の入力、状態、経路が残る。
- **Unresolved**: 元の失敗条件または影響が残る。
- **Unknown**: コード、実行条件、仕様、権限の情報が不足しているため判定できない。

候補を一意に特定できた場合だけ、[output-templates.md](output-templates.md) の対応する返信を root comment への同じレビュースレッドに投稿する。返信結果は次の 3 種だけを区別する。

- **投稿成功**: `review-comments.reply` の `status=ok`。返信を投稿し、レスポンスの再取得で本文・投稿者・root への `in_reply_to_id` を検証できた。
- **already-applied**: `status=already_applied`。同 body・同 actor・同 root の返信が既に存在するため投稿しなかった（リトライや二重実行の結果）。返された既存コメント ID を `classification_reply_id` として採用してよい。
- **stop**: `status=failed` / `unknown_outcome`（投稿失敗で再読取しても exact match を adopt できなかった場合など）。同じ run で retry せず、Resolve の対象にもしない。

`plan` が `reuse` を返した場合は投稿せず、既存の tail 返信を今回の分類 anchor として記録する。`Partial`、`Unresolved`、`Unknown` の返信は分類として記録してもスレッドを Resolve しない。root の特定自体が曖昧な場合は `Unknown` として返信せず、Resolve もしない。候補 root が 0 件（初期スナップショットのスレッド 0 件）の場合は対象 thread を選べないため、`plan` と分類返信の段を飛ばして `gate` に進む。

### gate に渡す分類 record

再分類の候補は Blocker と Nit / Consider / FYI のすべてについて評価・返信し、確認できた分類 record を今回の実行中はすべて保持する。一方 `gate` の `records` には、元 root comment のラベルが **Blocker** のものだけを選んで渡す。root の本文と REST / GraphQL の ID の照合、分類返信・anchor の検証は引き続き skill が担当する。任意指摘の未解消だけでは LGTM を妨げないが、分類結果は報告し、`Partial` / `Unresolved` / `Unknown` の thread を自動 Resolve しない。

`gate` には、今回の対象選定に使った初期 `reconcile` の `snapshot` 全体と `reviewer_login` を必須で渡す。snapshot を自分の指摘や Blocker だけに絞らず、返信や Resolve 後の取得結果で差し替えない。`snapshot.threads` が 0 件のときは、「最新 head のレビュー範囲」節に従って `reviews.read` から一意に特定した自分の直近の完了済みレビューの射影（`id` / `commit_id` / `user.login`）を `prior_review`（`review_id` / `commit_id` / `reviewer_login`）として必須で渡す。helper は次を検証し、不一致なら `stop` を返す。

- snapshot に thread がある場合、その `reviewer_login` が書いた root が少なくとも一つある（Resolve 済みも含む）。login の取り違えで空集合同士が一致するのを防ぐ。
- スレッド 0 件の snapshot では root が存在しないため、`prior_review` の `review_id`（正の整数）、`commit_id`（40 桁 hex）、`reviewer_login`（非空文字列）を検証し、`reviewer_login` との一致を要求する。root は要求しない。thread がある snapshot に `prior_review` が渡されても参照しないので、常時渡す実装でも判定は分岐しない。
- 自分の未 Resolve の root のうち本文が `**Blocker**: ` で始まるものと、`records` の `root_comment_id` の集合が一致する。ラウンド開始前に Resolve 済みの Blocker は含めない。
- record に重複がなく、thread・reviewer が snapshot の対象と一致し、分類返信 ID が正の整数で、`verification_head_sha` が gate の評価対象 head と一致する。

元 Blocker がない場合だけ空の `records` が正当である。元 Blocker がない場合とは、自分の未 Resolve の root に `**Blocker**: ` で始まるものがない場合と、インライン指摘を投稿せず `snapshot.threads` が 0 件（スレッド 0 件）の場合の両方を指す。元 Blocker のラベルや対象を一意に確認できない、分類が `Unknown`、返信が未確認（投稿失敗・`stop`、または anchor を検証できない）なら、LGTM の判定を止めて理由を報告する。元 Blocker の `Partial` / `Unresolved` は `records` に含めて `blocked` とし、重要な unknown は `full_review.important_unknowns` に反映して LGTM を止める。任意指摘でも今回スコープの不具合・必須条件違反が確認された場合は、元ラベルに関係なく最新 head のレビューで Blocker として評価する。ラベルの妥当性や最新 head のレビュー範囲は helper で判断しない。

## 最新 head のレビュー範囲

- 初回は従来どおり PR 全体をレビューする。再チェックの基準は同じ PR で自分が投稿した直近の完了済み Review-skill レビューの `commit_id` とする。`reviews.read` の投稿者、本文形式（[output-templates.md](output-templates.md)）、投稿日時から一意に特定する。workflow の会話に前回 review ID / SHA があっても API と照合する。第三者のレビューや単なる返信は基準にしない。対象候補の分類返信後に `pr.read` で head SHA を再確認する。
- ローカル checkout が対象リポジトリと一致し、基準 SHA と `pr.read` で固定した最新 head SHA の Git オブジェクトが利用可能なら、`git merge-base --is-ancestor <前回SHA> <最新SHA>` を確認して `git diff <前回SHA> <最新SHA>` で修正差分を読む。checkout や working tree は切り替えない。差分が空でも既存指摘を元の失敗条件で再評価し、前回レビューと合わせて最新 head を判定する。
- 基準が一意に決まらない、オブジェクトがない、checkout の対象が異なる、または rebase / force-push で非祖先なら、既存の `pr.diff.read` で PR 全体のレビューに戻す。理由と対象範囲を報告する。GitHub 操作には既存の gh dispatcher を使い、自動 fetch や新しい gh Action は使わない。
- 基準が使える場合は既存指摘と修正差分、その影響先に集中する。変更した共有コード・型・設定の呼び出し元や契約を辿り、変更行外に現れる回帰も確認する。未変更範囲を新しい観点でゼロから再探索しない。今回の PR が導入・悪化させた失敗経路や受け入れ条件違反に気づいたら、修正差分外でも通常の Finding とし、前回の見落としなら明示する。無関係な問題は [review-criteria.md](review-criteria.md) の別 Issue 候補に分離する。
- `gate` の入力名 `full_review` は維持する。この入力は上記の範囲で、前回レビューとその後の変更確認を合わせて固定した最新 head を評価した結果であり、helper にスコープ判定を移さない。
- 上記の必須判定 record の元 Blocker がすべて `Resolved` と確認でき、かつ最新 head のレビューで今回スコープの Blocker がない場合だけ、最新 head に固定した `reviews.create` の `COMMENT` レビューで `LGTM` を投稿する。任意指摘だけが未解消ならその旨を本文と報告に残す。元 Blocker の `Partial`、`Unresolved`、`Unknown`、判断できない重要な条件、または新しい Blocker が一つでもあれば LGTM を投稿しない。
- LGTM の投稿前に payload を検証し、投稿後は [投稿 API](posting-api.md) に従って読み戻し済みの `reviews.create` の結果を確認する。検証できた LGTM だけを LGTM として報告し、失敗・不明な場合は LGTM として報告しない。

## 安全な投稿順序

### 1. 返信と分類

初期スナップショットから候補を一意に特定し、各 root comment に今回の分類を materialize する（`reuse` は過去の返信を現在 head の証明として扱わず、今回の再検証結果を既存 anchor に結び付けるだけである）。投稿成功または already-applied の返信について `(thread_id, root_comment_id, reviewer_login, classification_reply_id)` を record として保持する。

### 2. 最新 head のレビュー

最新 head を再取得し、上記の範囲でレビューして今回スコープの新しい指摘を通常のレビュー結果に含める。Blocker が残る、または重要な判定が `Unknown` の場合は LGTM を投稿しない。

### 3. 検証済み LGTM

Blocker がないことを確認した後でだけ、固定した最新 head に対する `COMMENT` の LGTM を投稿し、上記の検証を行う。LGTM は「レビューが通った」記録であり、スレッドを自動的に Resolve しない。

## 明示指示による Resolve

Resolve は「この会話は終わった」記録であり、LGTM とは独立した操作である。明示指示があった thread だけを対象に行い、自動 Resolve は、委譲タスクで自動 Resolve を明示指定された場合（workflow コンテキスト、次節）を除いて行わない。

1. ユーザーが Resolve を明示指示した thread だけを対象にする。`Partial`、`Unresolved`、`Unknown`、他者の root、ユーザー判断待ちの議論は、指示があっても Resolve しない。
2. Resolve の前に、そのスレッドに閉会コメント（対象の会話と判断を要約した返信）を投稿する。投稿には `review-comments.reply` を使い、投稿成功または already-applied を確認する。
3. `review-threads.read` で対象の PR、`thread_id`、`root_comment_id`、root の `reviewer_login` が指示の対象と一致することを確認する。対象不一致、取得失敗、root の特定不能なら Resolve しない。
4. 対象がまだ未解決なら `review-threads.resolve` を実行し、直後に同じ対象を再取得して、対象が一致したまま `resolved=true` であることを確認する。`status=ok` または `status=already_applied` でも、この再取得を通らなければ成功と数えない。
5. `failed`、`unknown_outcome`、head の変化（開始時に記録した head、または LGTM・分類評価時から head が進んでいる場合）、取得失敗、状態不一致は成功として扱わず、その thread を未解決または不明として報告する。結果不明のまま再試行しない。

この方針により、LGTM のない自動 Resolve、単なる push を根拠にした Resolve、対象を取り違えた Resolve は設計上存在しない。明示指示がなく、workflow コンテキストの委譲（次節）による自動 Resolve の指定もないすべてのスレッドは、`Partial`、`Unresolved`、`Unknown`、他者の投稿、ユーザー判断待ちを含め、未解決のまま保持する。

## Workflow コンテキストの自動 Resolve

再チェックの委譲タスクが自動 Resolve を明示的に指定した場合（workflow コンテキスト）に限り、次の条件をすべて満たす thread だけを自動で Resolve できる。それ以外（workflow 外・手動フロー）は前節のとおり明示指示のみで、自動 Resolve はしない。

- 対象: この run の再チェックで root が自分の指摘・未 Resolve と確認でき、tail に `Resolved` 分類の返信がある thread（投稿成功、already-applied で採用した既存返信、plan の `reuse` anchor を含む）。`Partial`、`Unresolved`、`Unknown`、他者の root、ユーザー判断待ちの議論は対象にしない。
- 前提: LGTM 検証が成立していること（`gate` が `lgtm_eligible`）。LGTM 自体が Resolve を意味するわけではなく、返信の確認と軽量チェックは独立に行う。
- 手順:
  1. fresh read（`review-threads.read`）で、① thread が対象 PR に属し未解決であること、② tail の返信が review 担当自身の `Resolved` 分類であること、の 2 点を確認する。この 2 点が確認できた thread だけを対象にする。
  2. `review-threads.resolve` で解決し、直後に同じ対象を再取得して、対象が一致したまま `resolved=true` であることを確認する。`status=ok` または `status=already_applied` でも、この再取得を通らなければ成功と数えない。
  3. `failed`、`unknown_outcome`、head の変化（LGTM 検証または分類評価時から head が進んでいる場合）、取得失敗、対象不一致は成功として扱わず、その thread を未解決または不明として報告する。結果不明のまま再試行しない。
- 軽量チェックのみ: 事前条件は上記 2 点の確認と `review-threads.resolve` の検証だけにする。Resolve 判定に追加のスナップショット検証や run をまたぐ状態を持ち込まず、廃止した機構も再導入しない。

workflow では `Resolved` 分類返信が閉会コメントを兼ねる。前節の手動フローと異なり、Resolve のために追加の返信を投稿する必要はない。

## レビュースレッドの特定

1. `review-threads.read` の `database_id` と、`review-comments.read` で取得したルートコメントの数値 ID を照合する。
2. `database_id`、GraphQL node ID、reply target のいずれかが欠落・重複・不一致なら `Unknown` / `STOP_UNKNOWN` とし、semantic reuse の path/line fallback は使わない。`path`、`line`、`outdated` は finding の補助確認に限り、ID の代用にしない。
3. 投稿した分類返信の ID をスレッドのコメント一覧で確認し、root comment、同じレビュアー、今回の `Resolved` 分類の三者が同じ会話に属することを検証する。

## 報告

ラウンド、最新 head SHA、レビュー基準と範囲（縮退時は理由も）、最新 head のレビュー結果、分類返信件数（投稿成功 / already-applied / stop を別集計）、検証済み LGTM の有無、Resolve（明示指示 / workflow コンテキスト）の成功・未解決・不明件数を簡潔に伝える。別 Issue 候補があれば独立して報告する。Resolve の失敗や結果不明を成功件数に含めず、対象外として保持した `Partial`、`Unresolved`、`Unknown`、他者のスレッド、ユーザー判断待ちの議論も明示する。

workflow コンテキストで自動 Resolve が指定された run では、reviewer が自分で Resolve せずオーケストレーターへ引き渡す場合（handoff）、報告に対象 thread ごとの verified target set として `(thread_id, root_comment_id, reviewer_login, classification_reply_id)`（「レビュースレッドの特定」の組と同一）を必ず含める。オーケストレーターはこの報告された組を対象の正とし、fresh read から対象を再構成しない。オーケストレーター側の完了確認は、`review-threads.resolve` の実行後に `review-threads.read` で各対象を再取得し、対象が一致したまま `resolved=true` であることを確認することである。
