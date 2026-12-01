# Antigravity workspace trust

Antigravity CLI（`agy`）のワークスペース信頼（`trustedWorkspaces`）を、`~/.gemini/antigravity-cli/settings.json` を一切書き換えずにセッション限定の `--settings` で扱うための契約と運用ガイド。Herdr スキル側の境界・承諾条件の正本は [`herdr/SKILL.md`](../SKILL.md#antigravity-workspace-trust) にあり、この文書はスクリプト契約とシェル直起動向けガイドを補完する。

## 背景と Claude との違い

`agy` は未信頼のディレクトリで起動すると、`Do you trust the contents of this project?` の信頼確認ダイアログで停止する。実機確認では、`trustedWorkspaces` は親ディレクトリ指定が効かず対象パスの完全一致が必要であり、一方で `--settings '{"trustedWorkspaces":["<realpath>"]}'` はそのセッション限定で適用され `settings.json` へ保存されない（既存の他設定も引き継がれる）。

Claude の [`herdr/scripts/claude-trust.sh`](../SKILL.md#claude-trust-approval) は CLI 側にセッション限定オプションがないため永続ファイルへ記録するが、`agy` ではユーザー設定ファイルへ一切書き込まない方針をとる。これにより、並列起動時の設定破損リスク、削除済みワークツリーパスの蓄積、ハーネス設定ファイルを改変しないリポジトリ方針との衝突を避けられる。

非ゴール:

- `~/.gemini/antigravity-cli/settings.json` への直接書き込みによる動的追記。
- `--dangerously-skip-permissions` によるツール実行承認の迂回。
- 全ディレクトリに対する無条件の自動信頼。

## 信頼境界と付与条件

ワークスペース信頼を付与すると、対象ディレクトリ内のプロジェクト設定（`.gemini/`、hooks、MCP サーバー、rules 等）がそのセッションで有効になる。無条件の自動信頼は禁止し、`herdr/scripts/start-agy.sh` は次のいずれかを満たす場合だけ起動する。いずれも満たさない場合は何も起動せず fail closed で停止する。

| `trust=` | 条件 | `--settings` 付与 | 用途・境界 |
| --- | --- | --- | --- |
| `already-trusted` | `settings.json`（読み取り専用）の `trustedWorkspaces` に正規化済み実パスが完全一致で含まれる | なし | 既にユーザーが永続承認済みのディレクトリ。呼び出し側の `--settings` があればそのまま渡す |
| `explicit-session` | `--trust-workspace` を明示指定 | あり | 1 回限りのセッション信頼。エージェントが指定する場合は [`herdr/SKILL.md`](../SKILL.md#antigravity-workspace-trust) の別個承諾が必須 |
| `allowed-root` | `--trust-under <dir>`（複数指定可）の正規化済みルート配下に収まる | あり | 許可した作業ルート配下のワークツリー等。`/` は拒否し、シンボリックリンク解決後にパスセグメント境界で判定する（`/work` は `/work-other` に一致しない） |
| `trusted-parent-worktree` | `--trust-parent-worktree` 指定かつ、対象が非 bare の親リポジトリに登録された有効なリンク済み git ワークツリーのルートで、親リポジトリのルートが `settings.json` で信頼済み | あり | 信頼済み親リポジトリ由来のリンク済みワークツリー。サブディレクトリ、通常チェックアウト、bare リポジトリ（`<dir>/.git` 形式を含む）、移動済み・未登録・`prunable` のワークツリー、git 管理外はすべて拒否する |

> **注意（`--trust-parent-worktree` / `--trust-under`）**: 親リポジトリや親ディレクトリが信頼済みでも、ワークツリーに外部 PR などの未信頼ブランチをチェックアウトしている場合、そのブランチに含まれるプロジェクト設定（hooks / MCP / rules 等）が有効になる。人間が信頼範囲を把握している作業ディレクトリに限って使用する。

## `herdr/scripts/start-agy.sh` の契約

`<herdr-skill-dir>` は実際に読んだ `herdr/SKILL.md` のディレクトリの絶対パスに置き換え、単発コマンドとして直接実行する。

```bash
"<herdr-skill-dir>/scripts/start-agy.sh" <pane-id> <agent-name> \
  [--trust-workspace] \
  [--trust-under <allowed-root>]... \
  [--trust-parent-worktree] \
  [--timeout <ms>] \
  [-- <agy-args>...]
```

共有の判定・正規化・JSON 組み立て・引数検査は `herdr/scripts/lib/agy-trust.sh` を正本とする。スクリプトは次の順に検証してから `herdr agent start --kind agy` を実行する。

1. **引数・パススルー検査**:
   - `<pane-id>`、`<agent-name>`、`--timeout`（1〜300000 ms、既定 60000）を検証する。
   - `--trust-under` に指定された全ルートを先に `realpath -e` で正規化し、存在しないディレクトリ、末尾 LF を含む制御文字付きパス、`/` を拒否する。
   - `--` 以降の `<agy-args>` に改行（CR/LF）が含まれる場合は起動前に拒否する（`herdr agent start` は複数行引数を拒否する）。
   - `<agy-args>` は `agy` の Go `flag` 引数消費規則（値付きフラグと真偽フラグの区別、単一ハイフン形式）に沿って走査する。値付きフラグの直後の `--` は値として消費し、後続フラグの検査をスキップしない。未知のフラグや値不足など消費規則を確定できない形は `unparseable-args` として起動前に拒否する。
   - `--dangerously-skip-permissions`（単一ハイフン `-dangerously-skip-permissions` や `=*` 形式を含む）は常に拒否する。
   - 値の欠落・空の `--settings` や複数回の `--settings`（`-settings` 形式を含む）は拒否する。
2. **Caller pinning と委譲スコープ**:
   - `HERDR_ENV=1`、`$HERDR_WORKSPACE_ID`、`$HERDR_PANE_ID` の整合を確認する。
   - 自分自身のペインへの起動は `scope-reject: self-pane`（終了コード 3）で拒否する。
   - 別ワークスペースへの起動は `herdr/scripts/lib/scope.sh` で辺を分類し、許可されない辺は終了コード 3・`scope-reject: <reason>` で停止する（[Technical delegation boundary](technical-delegation-boundary.md)）。
3. **ペイン作業ディレクトリの正規化**:
   - `herdr pane get <pane-id>` から `foreground_cwd`（無ければ `cwd`）を末尾 LF を失わない形で抽出し、`realpath -e` でシンボリックリンク解決と存在確認を行う。シンボリックリンク先を含め、末尾 LF や制御文字を持つパスは拒否する。
4. **読み取り専用の `settings.json` 判定と信頼境界チェック**:
   - `${ANTIGRAVITY_SETTINGS_FILE:-~/.gemini/antigravity-cli/settings.json}` について、正規ファイルでない対象（ディレクトリ、FIFO、ソケット、デバイス）をブロッキング読み取りの前に `unreadable` として除外し、正規ファイルのみを 1 回の読み取り（`O_NONBLOCK` + `fstat` 確認）で厳密 JSON（Node `JSON.parse`）として分類する。状態語彙は `missing-file`、`unreadable`、`invalid-json`、`unexpected-shape`、`untrusted`、`trusted`。
   - `settings.json` は一切書き換えない。欠落・読取不可・不正 JSON・想定外形状はすべて未信頼として扱い、初期化や修復はしない。
   - `--trust-parent-worktree` は、`GIT_*` 環境変数を隔離したうえで親リポジトリの `git worktree list --porcelain -z` と親チェックアウト自身の Git 状態（`--is-bare-repository=false`、`--is-inside-work-tree=true`、共通 Git ディレクトリ一致）を検証し、非 bare の親に登録された有効なリンク済みワークツリーの正規化パスと完全一致する場合だけ許可する。
   - `trusted` でなく、いずれの信頼境界オプションも満たさない場合は、理由（`unapproved`、`outside-allowed-root`、`not-trusted-parent-worktree`、`outside-policy`）と案内を stderr に出して終了コード 1 で停止する。
5. **既存 `--settings` との衝突回避と JSON 組み立て**:
   - セッション信頼の付与が必要なときに呼び出し側も `--settings`（または `-settings` / `=*`）を指定していた場合は、上書きや重複指定を行わず `settings-conflict` で起動前に停止する（復旧は `--settings` を外して再実行するか、対象ディレクトリで `agy` を手動起動して信頼承認してから再実行する）。
   - 既に `already-trusted` の場合は `--settings` を付与しないため、呼び出し側の `--settings` をそのまま渡す。
   - 付与する JSON は Node の `JSON.stringify` で単一行 `{"trustedWorkspaces":["<realpath>"]}` として組み立てる（空白・引用符・バックスラッシュを含むパスでも安全）。
6. **起動と有界待機**:
   - 起動直前に stderr へ監査行を出す: `agy-launch: pane=<pane-id> agent=<agent-name> trust=<mode> settings_injected=<yes|no> cwd=<realpath>`。
   - `herdr agent start <agent-name> --kind agy --pane <pane-id> --timeout <ms> [-- ...]` を実行し、`herdr agent wait <pane-id> --until idle --until done --until blocked --timeout <ms>` で待機する。
   - `blocked` を検知した場合は停止し、ペインをそのまま残して人間の確認へ返す。ペインのリネームやプロンプト送信は呼び出し側の責務とする。

終了コード:

| コード | 意味 |
| --- | --- |
| `0` | 起動と対話準備完了を確認 |
| `1` | 検証失敗、信頼拒否（`agy-trust:`）、`--settings` 衝突、起動または待機失敗 |
| `2` | 使用法エラー（必須引数不足、未知オプション、空値） |
| `3` | 委譲スコープ拒否（`scope-reject: <reason>`） |

## シェル直起動向けの運用ガイド

シェルから直接 `agy` を起動する場合も、許可した親ディレクトリ配下かつ `--settings` 未指定時だけセッション限定で `trustedWorkspaces` を付与するラッパー関数を `~/.bashrc` または `~/.zshrc` に置くと、`settings.json` を書き換えずに信頼確認ダイアログを省ける。

次の要件を守ること:

- 許可する親ディレクトリを明示的な配列に限定し、`/` や全ディレクトリを対象にしない。
- シンボリックリンク解決（`realpath -e`）は末尾 LF を失わないよう終端センチネル付きで取得し、制御文字を含む実パスを除外したうえでパスセグメント境界で判定する。
- `agy` の引数消費規則（値付きフラグが直後の `--` を値として消費する点を含む）に沿って走査し、`--settings`（`-settings`、`--settings=*`、`-settings=*` を含む）、ヘルプ（`-h`/`--help`）、サブコマンド実行時、および未知フラグや値不足など消費規則を確定できない場合は何も付与せずそのまま `command agy` へ渡す。
- JSON は `jq` で組み立て、文字列連結しない。`jq` が使えない・正規化に失敗した場合は付与せず素通しする。
- `--dangerously-skip-permissions` は付与しない。

Bash / Zsh 両対応の例（`<allowed-workspace-root>` と `<allowed-worktrees-root>` は自身の環境の絶対パスに置き換える）:

```bash
agy() {
  # 許可する親ディレクトリを明示的に列挙する（"/" は指定しない）。
  local allowed_roots=(
    "<allowed-workspace-root>"
    "<allowed-worktrees-root>"
  )

  # サブコマンド実行時は --settings を付与せず素通しする。
  case "${1:-}" in
    acp | agent | agents | changelog | conversations | help | install | \
    mcp | mic-serve | models | plugin | plugins | remote-control | update)
      command agy "$@"
      return
      ;;
  esac

  # agy の Go flag 消費規則に沿って走査する。--settings / -h / --help、
  # 未知フラグ、値不足など安全に確定できない場合は付与せず素通しする。
  local arg='' stripped='' name='' has_eq=0 skip_next=0
  for arg in "$@"; do
    if [ "$skip_next" -eq 1 ]; then
      skip_next=0
      continue
    fi
    case "$arg" in
      --) break ;;
      -) break ;;
      ---*) command agy "$@"; return ;;
      --*) stripped="${arg#--}" ;;
      -*) stripped="${arg#-}" ;;
      *) break ;;
    esac
    case "$stripped" in
      *=*) has_eq=1; name="${stripped%%=*}" ;;
      *) has_eq=0; name="$stripped" ;;
    esac
    case "$name" in
      h | help | settings | dangerously-skip-permissions)
        command agy "$@"
        return
        ;;
      add-dir | agent | conversation | effort | i | input-format | json-schema | \
      log-file | mode | model | output-format | p | print | print-timeout | \
      project | prompt | prompt-interactive | r | resume)
        [ "$has_eq" -eq 1 ] || skip_next=1
        ;;
      c | continue | disable-slash-commands | \
      new-project | remote-agent | remote-control | sandbox)
        ;;
      *)
        command agy "$@"
        return
        ;;
    esac
  done
  if [ "$skip_next" -eq 1 ]; then
    command agy "$@"
    return
  fi

  # 現在ディレクトリをシンボリックリンク解決する（末尾 LF を失わないよう終端センチネルを付与）。
  local real_pwd=''
  real_pwd="$(realpath -e -- "$PWD" 2>/dev/null && printf 'x')" || {
    command agy "$@"
    return
  }
  case "$real_pwd" in
    *$'\nx') real_pwd="${real_pwd%$'\nx'}" ;;
    *) command agy "$@"; return ;;
  esac
  case "$real_pwd" in
    /*) ;;
    *) command agy "$@"; return ;;
  esac
  case "$real_pwd" in
    *[[:cntrl:]]*) command agy "$@"; return ;;
  esac

  # 許可済み親ディレクトリ配下かどうかをセグメント境界で判定する。
  local root='' real_root='' matched=0
  for root in "${allowed_roots[@]}"; do
    real_root="$(realpath -e -- "$root" 2>/dev/null && printf 'x')" || continue
    case "$real_root" in
      *$'\nx') real_root="${real_root%$'\nx'}" ;;
      *) continue ;;
    esac
    case "$real_root" in
      /*) ;;
      *) continue ;;
    esac
    case "$real_root" in
      *[[:cntrl:]]*) continue ;;
    esac
    [ -d "$real_root" ] && [ "$real_root" != "/" ] || continue
    if [ "$real_pwd" = "$real_root" ] || [ "${real_pwd#"$real_root"/}" != "$real_pwd" ]; then
      matched=1
      break
    fi
  done

  if [ "$matched" -ne 1 ] || ! command -v jq >/dev/null 2>&1; then
    command agy "$@"
    return
  fi

  local settings_json=''
  settings_json="$(jq -cn --arg dir "$real_pwd" '{trustedWorkspaces: [$dir]}' 2>/dev/null)" || {
    command agy "$@"
    return
  }

  command agy --settings "$settings_json" "$@"
}
```

サンドボックス権限や配布先の読み取り許可（`read_file(<dist-root>/releases)`、`command(<link-dir>/gh/scripts/gh.sh)` 等）はワークスペース信頼とは別の設定である。[`_docs/skill-distribution.md`](../../_docs/skill-distribution.md#sandboxed-harnesses) を参照する。
