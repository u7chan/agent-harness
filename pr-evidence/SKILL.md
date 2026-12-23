---
name: pr-evidence
description: PR 本文に UI の変更前後のスクリーンショットや動画を載せる。「エビデンス付きで PR 作って」「この PR に画面を貼って」と頼まれたときや、リポジトリの指示で画面の証跡を求められたときに使う。
---

# PR エビデンス

ブラウザ操作は `playwright-cli`、GitHub への書き込みは `gh`（2.99.0 以降）で行う。

## 撮る

- 差分で変わった画面だけを、変更前後とも同じ画面サイズで、最少の枚数にする。新規画面は変更後だけでよい。
- 変更前は、一時的な git worktree で base を動かして撮る。難しければ変更後だけ載せ、理由を本文に書く。
- 変更箇所を枠で囲む。変更前は赤 `#d6262b`、変更後は緑 `#1a8a3a`。`e5` は直前の `snapshot` の ref に置き換える。

  ```bash
  playwright-cli eval "el => { el.style.outline = '3px dashed #1a8a3a'; el.style.outlineOffset = '4px' }" e5
  playwright-cli screenshot --filename=<tmp>/after.png
  ```

- 動画は、アニメーションやドラッグなど動きが要点のときだけ撮る。webm のまま添付できる。GIF が必要なら変換する。

  ```bash
  ffmpeg -i <tmp>/in.webm -vf "fps=10,scale=800:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse" <tmp>/out.gif
  ```

- ファイルは `mktemp -d` で作ったリポジトリ外の `<tmp>` に置き、コミットしない。1 ファイル 10MB までにする。
- 載せる前に必ず開き、枠の位置と、個人情報やトークンが写っていないことを確かめる。

## 載せる

- PR 本文の `## UI Evidence` に 1 か所だけ置く。PR コメントには貼らない。
- 変更前後は 2 列の表に並べ、`![何の画面か](<tmp>/after.png)` のように絶対パスで参照する。同じパスを `--attach` に渡すと、アップロード先の URL に置き換わる。
- 既存の PR は本文を読んでから、この節だけを書き換える。新規なら `gh pr create` に同じ指定をする。

  ```bash
  gh pr edit <番号> --body-file <tmp>/body.md --attach <tmp>/before.png --attach <tmp>/after.png
  ```

- 最後に `gh pr view <番号> --json body` で読み直し、画像が URL になり、ローカルパスが残っていないことを確かめる。失敗や結果不明を成功として扱わない。
