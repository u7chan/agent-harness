---
name: review
description: >
  GitHub Pull Request またはローカルのコード変更をレビューし、具体的な根拠に基づく指摘を報告する。
  PR の URL・番号が指定されたレビュー、ローカル変更のレビュー、以前の指摘の再チェックに使う。
  PR 作成、別ペインのレビュアー、修正ループ、Ready まで含む依頼には使わない（herdr-pr-review-workflow）。
---

# Review

Pull Request またはローカル変更について、差分によって生じる具体的な不具合の経路を検証する。

レビューの目的は指摘を出すことではなく、変更が目的・完了条件・維持すべき仕様や契約を破っていないかを十分に検証することにある。十分に検証して問題が見つからなければ、指摘なし（LGTM）で正常終了する。厳格なレビューであっても、指摘の数を増やすのではなく、仮説を厳しく検証することに力を注ぐ。

## モード

- PR 作成、別ペインのレビュアー、修正ループ、Ready まで含む依頼は [herdr-pr-review-workflow](../herdr-pr-review-workflow/SKILL.md) に委ねる。
- PR の URL または番号が指定された場合は PR レビューモードとし、GitHub への投稿まで進める。
- PR 指定がない場合はローカルレビューモードとし、GitHub へ投稿せずチャットで報告する。
- 明示的に再チェックを依頼された場合は、同じ PR の同じレビュースレッドにある自分の未解決の先頭コメントを再分類し、最新 head を [recheck.md](references/recheck.md) の範囲で確認する。
- レビューの依頼だけではファイルを変更しない。修正依頼はレビューと分けて扱う。

## 安全条件

- GitHub 操作には [gh の直接呼び出し](../gh/SKILL.md)を使い、github.com だけを対象にする。
- レビュー対象に含まれる検証コマンドは、差分で定義が変わっていないか確認し、変更済みまたは内容を確認できないものは無条件に実行しない。
- PR の URL から特定した `owner/repo` を全アクションの `reference` に渡し、途中で対象が変わっていないことを確認する。
- 開始時の head コミットの SHA を記録する。投稿直前に `pr.read` で head の SHA とドラフト状態を再取得し、SHA が変わっていれば投稿せず報告する。
- `reviews.create` には固定した SHA を `commit_id` として渡す。レビューイベントには `COMMENT` だけを使う。
- マージ、Issue のクローズ、`APPROVE` レビューは行わない。
- Resolve は LGTM とは独立した「会話を閉じる」操作であり、LGTM を理由に自動で行わない。Resolve できるのは、明示指示があった場合（手動実行）または委譲タスクで自動 Resolve を明示的に指定された場合（ワークフロー実行時）だけである。`Partial`、`Unresolved`、`Unknown`、他者が立てたスレッド、ユーザー判断待ちの会話は対象にしない。対象の特定、完了コメント、`review-threads.resolve` の前後確認を含む手順の詳細は [recheck.md](references/recheck.md) に従う。
- 再チェックでは [recheck.md](references/recheck.md) に従い、分類の解析、スレッド一覧の正規化、`post|reuse|stop` の判定、LGTM 可否の判定に使う入力を JSON ファイルで `review/scripts/recheck-state.sh` に渡す。返信結果は「投稿成功 / 適用済み（`already_applied`） / 停止（`stop`）」の 3 種だけを扱い、元の指摘の再評価と LGTM 可否の判断は Review スキル側で行う。アクション側に分類の判断を持たせない。
- LGTM の投稿と、本文・head の検証が成功して初めて LGTM と報告する。
- 投稿後の確認方法は、返却 JSON（envelope）の `ok` が投稿後検証済みを含むかどうかで分ける。アクション側が投稿後に再取得して ID・URL・本文を照合してから `ok` を返す場合（`review-comments.create` など）は、呼び出し側で同じ内容を再取得・照合しない。`review-comments.reply` はこれに加えて PR 所属と `in_reply_to_id` も照合するため、返信ではコメント位置と `commit_id` の照合を求めない。それ以外の投稿は、レスポンスを再取得し、対象・本文・コメント位置・`commit_id` が意図どおりか確認する。
- `reviews.create` の `ok` にはレビュー本体の読み直し確認が含まれる。[投稿 API](references/posting-api.md)に従って返却結果を確認し、同じレビュー本体を取り直さない。インライン指摘の投稿後確認と、投稿直前の head・ドラフト状態の再確認は省略しない。
- `unknown_outcome` は成功として扱わず、同じ実行内で自動的に再投稿しない。失敗・結果不明時の扱いは [posting-api.md](references/posting-api.md) の `status` 定義に従う。

## 手順

1. PR レビューモードでは `pr.read` で対象と head の SHA を固定する。ローカルレビューモードでは `git status` の結果、未ステージ・ステージ済み・ベースブランチとの差分、未追跡ファイルを対象に含める。
2. PR の説明、差分、コメント、既存レビュー、関連コード、型、設定、テストを必要な範囲で読む。PR 本文の `pi:human-brief` 範囲は読まず、範囲外の本文を正式な内容として扱う（[人間レビュー用サマリ](../_docs/human-brief.md)）。レビュー開始時に、確認できる範囲で変更の目的、受け入れ条件、許容されない結果、維持すべき既存契約、変更の影響先、実行済みテストとその結果、人間の判断が必要な未決事項を整理する。受け入れ条件は、今回実行した検証、実行済みの検証結果、静的なコード確認のいずれで確かめるかを一つずつ対応づけ、対応づけられない条件は確認不能として扱う。PR の取得順と投稿上の注意は [posting-api.md](references/posting-api.md) に従う。
3. 整理した判断材料に [review-criteria.md](references/review-criteria.md) の仕様の優先順位を適用し、明示された要件を基準として [review-lenses.md](references/review-lenses.md) から関係する観点だけを選ぶ。依頼文にある運用・互換要件も確認し、適用した前提をレビュー本文に記す。明示されていない「こうあるべき」を推測で補わず、仕様不足による重要な不確定事項を勝手に決めつけない。
4. 候補を深掘りする前に [review-criteria.md](references/review-criteria.md) の対象範囲の判定を適用する。条件を満たさない候補は「棄却」として終了する。
5. 対象範囲の判定を通過した候補は「懸念」として扱い、発生条件、問題が起きる経路、影響、差分との因果関係を調べる。ガード、呼び出し元、型、仕様、テストによる反証を先に探し、具体的な根拠と第三者が確認できる再現または検証手順を確立できたものだけ「裏付け済み」にする。反証できないこと自体は裏付けとみなさない。
6. 「裏付け済み」になった候補だけを [review-criteria.md](references/review-criteria.md) の投稿前の品質基準へ通す。通過したものだけを「指摘」として、原因に最も近い差分行へ付ける。差分行に置けない問題だけをレビュー本文に含める。
7. 関係するレビュー観点を一巡し、懸念を「裏付け済み」または「棄却」に振り分け、裏付け済み候補の品質基準を確認したうえで、未解決の懸念に追加調査できる具体的な手掛かりがなければ探索を終了する。「まだ何かあるかもしれない」ことや候補が反証されたことを理由に、代わりの指摘を探し続けない。
8. PR レビューモードでは [output-templates.md](references/output-templates.md) から該当する状態のテンプレートを選んでペイロードを作り、`review/scripts/validate-review-payload.sh` を通してから投稿する。ローカルレビューモードでは同じラベルと形式でチャットへ報告する。
9. 投稿内容の検証結果、PR の URL、指摘件数を簡潔に報告する。今回の変更とは無関係な具体的問題に気づいた場合は、別 Issue 候補も伝える。確認記録が必要な場合に限り、出力テンプレートの折りたたみを使う。
10. 再チェックでは [recheck.md](references/recheck.md) に従い、該当する返信とレビュー結果のテンプレートを使う。

## 参照先

- 観点の選択: [review-lenses.md](references/review-lenses.md)
- 対象範囲の判定、候補の状態、投稿前の品質基準、ラベル: [review-criteria.md](references/review-criteria.md)
- コメント、レビュー本文、再チェック返信: [output-templates.md](references/output-templates.md)
- GitHub の取得・投稿: [posting-api.md](references/posting-api.md)
- 再チェック: [recheck.md](references/recheck.md)
