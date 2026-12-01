---
name: herdr
description: Herdr の別ペインにいるコーディングエージェントへ作業を委譲する。Herdr の明示指定、または Herdr という名前を挙げずに「別ペイン」（another pane / separate pane）への委譲・調査・プロンプト送信・エージェント間調整を依頼された場合に使う。HERDR_ENV=1 が必要。
---

# Herdr

ペインとエージェントの操作には既存の `herdr` CLI を使う。ワークスペース、worktree、ペインを暗黙的に作成しない。

## Preflight

```bash
test "${HERDR_ENV:-}" = 1 || exit 1
command -v herdr >/dev/null || exit 1
```

ペイン ID とワークスペース ID は Herdr の JSON 応答から解決し、推測しない。worktree ワークスペースの作成・削除は、ユーザーが明示的に依頼した場合だけ `herdr worktree create` と `herdr worktree remove` で行う。呼び出し元のチェックアウトは `--cwd "$PWD"`（または `--workspace "$HERDR_WORKSPACE_ID"`）で固定する。固定しない呼び出しは呼び出し元の cwd ではなくクライアントでフォーカス中のワークスペースに従う。

## Caller pinning

委譲には `$HERDR_WORKSPACE_ID` と `$HERDR_PANE_ID` の両方が必要である。いずれかが空であるか、`$HERDR_PANE_ID` のワークスペース接頭辞が `$HERDR_WORKSPACE_ID` と一致しない場合は、引数なしのコマンドへフォールバックせずそのまま停止する（fail closed）。ID は Herdr の JSON 応答だけから取得し、表示順、ラベル、モデル名、UI フォーカス、TUI で選択中のマシンからは推測しない。

## Resolve the delegation target

この節を候補の解決、分岐、停止条件の正本とする。「別ペイン」「another pane」は物理的に隣接するペインではなく現在の Herdr サーバーにある呼び出し元のワークスペース内の別ペインを意味する。ペインではなく Herdr の worktree ワークスペースが指定された場合は [Worktree workspaces](#worktree-workspaces) に従う。これらはスキルに従うエージェント向けの運用上の安全策であり、技術的な強制境界を追加するものではない。

強い境界に必要な不変条件と責務分担は [Technical delegation boundary](references/technical-delegation-boundary.md) に定義されている。このスキルやラッパーにそれ以上の保証があると推測しない。

### Server scope

ワークスペース ID、ペイン ID、エージェント名はサーバー内でのみ一意であり、別サーバーにも同じ `w1:p1`、ワークスペース ID、エージェント名が存在しうる。通常の委譲はサーバーをまたがず、対象範囲は呼び出し元ペインが継承した `herdr` コンテキストと、そのサーバー内の `$HERDR_WORKSPACE_ID` に限定される。

Herdr TUI で選択するマシンを変えても、CLI の対象サーバーは切り替わらない。ペイン内の `herdr` コマンドは、UI で選択されているマシンに関係なく、ペインが継承したセッション/socket のコンテキストを使い続ける。選択中のマシンから委譲先を解決しない。別マシンへの委譲は通常の委譲の対象外であり、現在のサーバー外を指す依頼を受けた場合は停止してユーザーに確認する。

### Candidate set

候補は次の応答だけから組み立てる。

```bash
herdr pane list --workspace "$HERDR_WORKSPACE_ID"
```

`$HERDR_PANE_ID` 自身は除外する。別ワークスペースのペインは [Worktree workspaces](#worktree-workspaces) で許可された辺の場合だけ候補となる。その場合も複数ワークスペースやマシンが混在した一覧ではなく `herdr pane list --workspace <that-workspace-id>` または `herdr worktree create` の応答から解決する。全体の `workspace list`、引数なしの `pane list` や `agent list`、`pane layout`、`herdr machine list`、その他のマシン横断の統合一覧、UI フォーカスは読み取り専用の確認材料としてだけ使い、そこから委譲候補を選ばない。

明示された条件を満たすペインがちょうど 1 つの場合だけ選択する。該当が 0 件または複数件の場合、ペインメタデータが不明な場合、JSON/API エラーが起きた場合はいずれも同様に扱う。代替候補を推測せず、[When the requested agent is absent](#when-the-requested-agent-is-absent) へ進むかユーザーに確認する。

### Spatial neighbors

方向（「左」「右」「上」「下」または `left`/`right`/`up`/`down`）が指定された場合は、その方向だけを問い合わせる。

```bash
herdr pane neighbor \
  --pane "$HERDR_PANE_ID" \
  --direction <left|right|up|down>
```

方向を指定しない「隣」では同じ起点から 4 方向すべてを問い合わせ、返された `neighbor_pane_id` の重複を除き、明示された条件を満たすペインがちょうど 1 つのときだけ使用する。複数残る場合は方向またはペインを質問する。各方向で返る隣接ペインは最大 1 つで、Herdr は距離・重なり・レイアウト順で解決する。

対象として読むのは `neighbor_pane_id` だけである。フィールドが存在しないか null なら隣接ペインはない。`pane_id`（起点）へフォールバックしない。対象の解決に `--current`、`--pane` なしの neighbor、引数なしの `pane layout` は使わない。終了コードが非 0 の場合や、不正な JSON、ワークスペース不一致の場合は停止し、グローバル検索へフォールバックしない。

指定した方向の隣接ペインが使用中で依頼条件に一致しない場合は、上書きも無断での方向変更もせずユーザーに確認する。空の対話シェルであれば、依頼されたエージェントを実行できる。

## When the requested agent is absent

検索対象を現在のワークスペースより広げずに分岐する。

- 位置指定なし：`$HERDR_WORKSPACE_ID` 内の既存の空の対話シェルを優先する。空きがあれば分割しない。
- 位置指定あり：解決した隣接ペインが空の対話シェルなら使用する。隣接ペインがなく、方向も指定されていない場合は、`$HERDR_PANE_ID` から明示的に分割して隣のペインを作る。指定方向に安全に作れない場合は別方向を推測せず、ユーザーに確認する。
- `$HERDR_WORKSPACE_ID` 内に利用可能なペインがなければ、`$HERDR_PANE_ID` から明示的に分割する。

分割とエージェント起動で返る ID はすべて JSON 応答から読む。起動後かつ委譲前に対話可能な状態とユーザー指定の仕様を検証する。実効値はハーネス別に確認し、Pi はエージェントが `$PI_*` から出す `effective:` 行、Claude は共有ランチャー `start-agent.sh` が出す `effective:` 行を正本とし、不明な値を一致とみなさない。起動手順は [Pane operations](#pane-operations) に従う。「指定エージェントがいない」と「利用可能なペインがない」を同一視しない。エージェント不在時の標準動作が分割というわけではない。

## Multi-pane layout

1 回の作業で複数の兄弟エージェントペインが必要な場合、場当たり的に分割せずレイアウト全体を計画する。

```bash
herdr/scripts/pane-layout.sh apply --count <panes> --label <team>
```

`plan --count <n> --area <WxH>` で Herdr を変更せずに同じグリッドをプレビューできる。
`apply` は `--count` 個ちょうどのペインを作成し、セル順で ID を返す。定数、グリッド選定、タブ方針、失敗時の動作は [Pane layout](references/pane-layout.md) を参照する。

計画済みレイアウトに限り、次の 2 つの例外がある。

- 無関係な空のシェルを流用しない。プランナーは既存ペインを計画したセルへ移動できないためである。単一ペインの委譲では [When the requested agent is absent](#when-the-requested-agent-is-absent) の再利用ルールを維持する。
- 現在のタブにチームが収まらないとプランナーが報告した場合は、確認なしで新しいタブを作成してよい。ワークスペースや worktree の作成には引き続きユーザーの明示的な依頼が必要である。

## Async delegation

通常の委譲は fire-and-forget で、`--wait` を使わない。既存エージェントへタスクを送り、後のターンで `herdr agent get` と `herdr agent read` を使って状態とターミナル出力を確認する。

親子間の直接的な結果返却には次の薄いラッパーを使う。子がサンドボックス内などで Herdr CLI やサーバーを使えないと分かっている場合は、委譲前に [親側で回収する](references/async-delegation.md#parent-side-result-collection) 方式を選ぶ（基準値の取得、`--collect` での委譲、`parent-collect-result.sh` での回収）。`<herdr-skill-dir>` は実際に読んだ `SKILL.md` のディレクトリの絶対パスに置き換え、コマンドは単体で直接実行する。

```bash
"<herdr-skill-dir>/scripts/parent-delegate-async.sh" <child-pane> "<prompt>"
"<herdr-skill-dir>/scripts/child-return-result.sh" <direct-parent-pane> <completed|blocked> "<body>"
```

配布先の読み取り許可は Herdr サーバーへの接続や委譲の許可とは別である（[Sandboxed harnesses](../_docs/skill-distribution.md#sandboxed-harnesses)）。

新しい親→子の委譲と、結果の返却を期待する追加タスクには必ず親ラッパーを使う。[Resolve the delegation target](#resolve-the-delegation-target) に従って対象を解決し、エージェント名ではなく返されたペイン ID を渡す。ラッパーも候補の成立条件に含める。ラッパーが存在しない、実行されていない、非 0 で終了する、またはその辺を拒否すると予測できる場合、その候補は無効である。許可された辺で対象を解決し直すか `blocked` を報告する。ラッパー用プロンプトを手作業で再構築せず、生の `herdr agent prompt`、別ラッパー、`pane send-text` へフォールバックしない。通信失敗や結果不明の場合は状態を確認せずに再送しない。scope 拒否と通信失敗は区別する。子ラッパー内部の生の `herdr agent prompt` は固定された返却経路であり、親→子で生のプロンプトを送る許可ではない。別 Herdr サーバーへの委譲は、ユーザーが対象ペインを明示しても非対応のため停止する。

親ラッパーはどちらの返却方式でも呼び出し元自身のペインを検証し、子への辺を分類する（[Worktree workspaces](#worktree-workspaces)）。直接返却する場合だけ、親ペインの ID と表示名、子ラッパーの絶対パスをプロンプトへ追加する。子ラッパーは状態と本文を親へ返し、書き込み直前に逆方向の同じスコープ検証を行う。拒否された辺には書き込まず、終了コード 3 と `scope-reject: <reason>` を返す。各委譲の辺には直接の親が必ず 1 つだけ存在する。ラッパーのプロトコル、表示名、失敗処理、worktree ルールは [Async delegation](references/async-delegation.md) を参照する。

ラッパーは引数と環境を検証し、既存の `herdr agent prompt` を 1 回呼ぶ。直接返却時の表示名取得に失敗した場合はペイン ID だけを使う。ラッパーは待機、再試行、キューイング、状態の永続化、Herdr リソースの作成を行わない。

結果の返却待ちで親をブロックしない。直接返却では親ペインにプロンプトが届く。ツール呼び出し中なら Pi は steering、Claude は queue として受け取り、現在のツール呼び出しが完了してから処理する。親回収では、バックグラウンドコマンドの終了を次のターンとして親へ返せるハーネスなら、`parent-collect-result.sh --wait <timeout-ms>` をバックグラウンドで開始してターンを終える。返せないハーネスでは次のターンに `--wait` なしで回収する。どちらも `sleep` によるポーリングのような長いフォアグラウンドコマンドで親を占有しない。

作業中の親への返却でエージェント種別に固有の問題が見つかった場合は、停止して再現手順を記録する。ラッパーへ待機やキューイングを追加しない。

## Worktree workspaces

委譲がワークスペース境界を越えられるのは、サーバー側状態または記録された grant が辺を許可する場合だけである。許可される辺は次の 3 種類とする。

- `same-workspace`：送信元と送信先が同じワークスペースに属する。
- `worktree-team`：`herdr workspace list` で両ワークスペースの `worktree.repo_root` が同じで、片方だけがリンク済み worktree（`worktree.is_linked_worktree`）である。元チェックアウトからリンク済み worktree への委譲と、worktree から元チェックアウトへの返却が可能である。2 つのリンク済み worktree 同士、または同じリポジトリの 2 つのチェックアウトは、`repo_root` が同じでも該当しない。
- `granted`：委譲スコープファイルに、両方向に適用される有効期限内の記録が存在する。形状ルールから導けない辺を人間が承認した場合は `herdr/scripts/scope-grant.sh` で grant を記録・一覧・取消する。`--target-repo` は特定のワークスペース ID ではなくそのリポジトリの全ワークスペースに grant を与える。記録はサーバー内でのみ一意なワークスペース ID をキーとし、ファイルはユーザー単位で共有される。そのため、同一ユーザーの別 Herdr サーバーに同じ ID のワークスペースペアがあっても記録上は適用されるが、サーバー間の委譲は引き続き非対応である。

ラッパーは書き込み直前に `herdr/scripts/lib/scope.sh` で各辺を分類する。拒否時は終了コード 3、stderr に `scope-reject: <reason>` を出し、対象に何も書かない。scope 拒否は通信失敗と区別する。判断できない場合もすべて拒否する（例：`herdr workspace list` の失敗や不正な応答、サーバーに存在しないワークスペース、リポジトリ間の関係が不明な場合、呼び出し元自身のペイン）。grant ファイルは人間の意思の記録であって権限境界ではない。[Technical delegation boundary](references/technical-delegation-boundary.md) を参照する。

読み取り専用の探索（`herdr workspace list`、`herdr worktree list --cwd "$PWD"`、`herdr pane list --workspace <linked-workspace-id>`）は引き続き許可する。worktree のライフサイクル操作は、ユーザーが明示的に依頼した場合に引き続き使用できる。

`herdr workspace create --cwd <path>` で作成したワークスペースには worktree 情報がないため、形状ルールから辺を導けない。[Workspaces without worktree information](references/async-delegation.md#workspaces-without-worktree-information) を参照する。

ユーザーが worktree ワークスペース内で自己完結するチームを依頼した場合は、[Worktree workspace teams](references/worktree-workspace-teams.md) に従って起動・調整する。
orchestrator-first 構成では、起動元（starter）が worktree を作成し、`worktree-team-start.sh --role orchestrator` でそのルートペインに orchestrator をちょうど 1 つ起動し、worktree 環境ブロックを渡す。その後 orchestrator がチームを作成・起動する（[Orchestrator-first](references/worktree-workspace-teams.md#orchestrator-first)）。starter は `herdr-issue-pr-workflow` の親に限らない。同じ `repo_root` から `worktree-team` 辺を導出できる親チェックアウトのペインなら、別のペイン（Pi または Claude）でもよい。ただしそのペインはキックオフゲートを通っていないため、ハーネス別の仕様をその場で選ばずプロファイルから解決する。起動・`launch:` 行・報告の正本は同節、プロファイル解決の正本は [Development Profiles](../_docs/pi-development.md) とする。

### Scope intent and intended crossings

スコープガードの目的は無関係なワークスペースやペインへの意図しない書き込みを防ぐことであり、意図した越境を一律に禁止することではない。`scope-reject` は辺の検証を求めるための停止地点であって操作そのものの禁止ではない。また、ガードは [Technical delegation boundary](references/technical-delegation-boundary.md) でいう運用上の安全策であり、権限境界ではない。意図した越境は次のいずれかの経路で完了する。

1. 実際の状態と対象を照合する。`herdr workspace list` と `herdr pane list --workspace <workspace-id>` でワークスペースとペインを解決し、ユーザーが指定した対象と一致することを確認する。
2. 理由を記録し、grant を優先する。人間が `herdr/scripts/scope-grant.sh grant --source <workspace> --target <workspace>|--target-repo <path> --by <name> --task <issue-or-pr>` で辺を記録し、通常のラッパー経由で越境する。両ラッパーが書き込み直前に grant を検証するため、これを優先経路とする。
3. ユーザー自身に実行してもらう。形状ルール上の許可された辺がなく、grant も適用されない場合、ユーザーが自分でチームを操作したい場合、または親が対象ワークスペースへ書き込んではならない場合は、[Fallback: user-started teams](references/worktree-workspace-teams.md#fallback-user-started-teams) のようにユーザーがコマンドを実行する。この場合の書き込み主体は人間となる。

拒否後に検証を迂回することは禁止である。ワークスペースをまたぐ生の `herdr agent prompt` や `herdr agent start`、手で再構築したラッパープロンプトは越境経路ではない。「ユーザーが依頼した」は生のプロンプトを使う理由にはならず、その依頼は上記 2 または 3 の経路で実現する。

## Claude trust approval

Claude のワークスペース信頼は設定ファイルの `projects[<正規化パス>].hasTrustDialogAccepted` に記録される。共有ランチャーはこの記録を読み取り専用で確認し、`true` 以外をすべて未承認として停止する。信頼するかどうかの判断は人間が行うものであり、この節を手順の正本とする。ワークフロー側の SKILL は同じ文を複製せず、この節を参照する。

未承認で停止したときは、対象の git ワークツリーのルートを渡して次を実行する。

```bash
herdr/scripts/claude-trust.sh "<worktree-root>"
```

パスはシェル向けに引用して渡す。ランチャーの停止行は引用済みのコマンドを出すので、そのまま実行できる。

**原則として人間が実行する**。承認は永続する設定の書き込みであり、委譲の許可（どのペインに何をさせるか）とは別の手順である。エージェントが人間の代わりに実行できるのは、次の条件をすべて満たす場合だけである。

1. 委譲の辺（許可された経路）と、実際に起動するペインを先に確定している。
2. 「正規化した対象パス」「書き込む設定ファイル」「このワークツリーの `.claude/` にある hooks や設定も今後信頼対象になること」の 3 点を示して、その対象への別個の承諾を人間から得ている。
3. 通常の起動依頼、チーム承認、scope grant を承諾の代用にしない。
4. 拒否または不明なら書かずに停止する。

承認後も元のスコープ付き起動経路を使う。ランチャーは読み取り専用のままで、`--dangerously-skip-permissions` を渡さない。

### What the approval covers

- 承認するのは、そのワークツリーが用意した `.claude/` の hooks、settings、permission rules、MCP サーバーなどが無人で適用されることである。CLI の信頼キーはリポジトリ単位でも解決されるが、ランチャーはペインの作業ディレクトリのキーだけを読むため、新しいワークツリーにはそのパスの記録が要る。
- 対象は git ワークツリーのルートだけである。サブディレクトリ、シンボリックリンク越しの別パス、git 管理外のディレクトリ、存在しないパスはコマンドが拒否する。その場合はそのディレクトリで `claude` を起動し、TUI の trust ダイアログで承認する。
- コマンドは正規化パス、信頼ファイル、現在の状態、書き込むキーを表示し、`missing-key` と `false` のときだけその 1 キーをマージする。`missing-file` は 0600 で新規作成し、`true` は無変更で成功する（冪等）。状態ファイルは厳密な JSON として読み、`Infinity` / `NaN` のような非標準の定数や 2 個目の文書は `invalid-json` として扱う。読み取れないファイル、破損したファイル、構造が異なるファイルは初期化せずに停止する。書き込みは CLI と同じ 2 スペースの整形で文書全体を置き換える（値と未知のキーはそのまま）。新規作成する文書は最小形なので、空の設定ディレクトリでは次回起動時に CLI 自身の初期設定が出ることがある（trust ダイアログではない）。
- 承認コマンド同士は信頼ファイルの隣のロックで直列化する。ロックが取れない場合は書かずに停止する。
- その信頼ファイルを共有する `claude` が動いている、または動いているかを確認できない場合は書かずに停止し、従来の TUI 承認へ案内する。各プロセスの設定先はそのプロセス自身の環境から読み、相対パスの `CLAUDE_CONFIG_DIR` はそのプロセスの作業ディレクトリを基準に解決する。書き込みの間は `claude` を起動しない。実行中プロセスの確認は procfs を要するため、procfs を読めない環境では常に停止する。
- アトミック置換だけでは設定の保全にならない。読み取りから置換までの間に Claude が別の設定を保存するとその変更は失われるため、ロックと「実行中は書かない」条件で重ならないことを前提にする。後から Claude が記録を落とした場合は、次回の起動が未承認で止まる（fail closed）。そのときはもう一度このコマンドを実行する。

`claude-trust.sh` は stdout に `target:` / `trust-file:` / `state:` / `key:` と最後の `result:` 行（`already-approved`、`approved`、`refused reason=<token>`）を出し、案内は stderr に出す。状態の語彙（`missing-file`、`unreadable`、`invalid-json`、`unexpected-shape`、`missing-key`、`false`、`true`）と信頼ファイルの解決規則は `herdr/scripts/lib/claude-trust.sh` にあり、ランチャーと共有する。ランチャーが未承認で停止するときの固定行も、このコマンドを案内する。

## Antigravity workspace trust

Antigravity CLI（`agy`）のワークスペース信頼（`trustedWorkspaces`）は、`~/.gemini/antigravity-cli/settings.json` を書き換えずにセッション限定の `--settings '{"trustedWorkspaces":["<realpath>"]}'` で扱う。Herdr の別ペインへ `agy` を起動する場合は `herdr/scripts/start-agy.sh` を使う。

```bash
"<herdr-skill-dir>/scripts/start-agy.sh" <pane-id> <agent-name> [--trust-workspace | --trust-under <dir> | --trust-parent-worktree] [-- <agy-args>...]
```

ランチャーは `settings.json` を読み取り専用で確認し、正規化済み実パスが既に `trustedWorkspaces` に含まれていれば `--settings` を付けずに起動する。未信頼の場合は無条件に自動信頼せず、そのまま停止する（fail closed）。`--dangerously-skip-permissions` は常に拒否し、セッション信頼の付与が必要なときに呼び出し側が既に `--settings` を指定している場合は `settings-conflict` で起動前に停止する。

**信頼付与の判断は人間が行う**。エージェントが `--trust-workspace` を指定してよいのは、次の条件をすべて満たす場合だけである。

1. 委譲の辺（許可された経路）と、実際に起動するペインを先に確定している（`start-agy.sh` 自身も `lib/scope.sh` で辺を検証する）。
2. 「正規化した対象パス」「`settings.json` を書き換えずセッション限定の `--settings` で `trustedWorkspaces` を渡すこと」「そのセッション中は対象ディレクトリ内のプロジェクト設定（`.gemini/`、hooks、MCP サーバー、rules 等）も信頼対象になること」の 3 点を示して、その対象への別個の承諾を人間から得ている。
3. 通常の起動依頼、チーム承認、scope grant を承諾の代用にしない。
4. 拒否または不明なら起動せず停止する。

`--trust-under <dir>`（許可済み親ディレクトリ配下、`realpath -e` 後のセグメント境界一致、`/` は拒否）と `--trust-parent-worktree`（`settings.json` で信頼済みの親リポジトリに属するリンク済み git ワークツリーのルート限定）も、人間が信頼範囲を把握したうえで明示的に使う。詳細な契約、状態語彙（`herdr/scripts/lib/agy-trust.sh`）、およびシェル直起動向けのラッパー関数例は [Antigravity workspace trust](references/agy-workspace-trust.md) を参照する。

## Pane operations

明示的に依頼されたペイン操作の前に、現在のワークスペースを確認する。

```bash
herdr pane list --workspace "$HERDR_WORKSPACE_ID"
herdr pane get <pane-id>
```

エージェント起動時は `$HERDR_WORKSPACE_ID` にある既存の対話ペインを使い、責務に基づいた名前を付ける。利用できるペインがなければ、フォーカスを変えずに `$HERDR_PANE_ID` から分割する。返されたペインとエージェントの ID を JSON から読み、ペイン ID に対して `--wait` なしでプロンプトを送る。

起動後、`herdr pane rename <pane-id> <name>` でペインラベルを同じ責務名に設定し、`herdr pane get <pane-id>` がその `label` を返すことを確認する。エージェント名とペインラベルは別物である。手動でラベルを付けない場合、`show_agent_labels_on_pane_borders = true` では `codex` など検出されたエージェント種別が表示される。

## Rules

- 共有作業は現在のワークスペースと worktree 内で行う。
- Herdr の worktree ワークスペースはユーザーの明示的な依頼がある場合だけ作成する。通常の独立ブランチでの作業は現在のワークスペースと worktree に留める（[Worktree workspaces](#worktree-workspaces)）。
- 明示的な依頼がない限り、ペインのクローズ、エージェントの強制終了、Herdr サーバーの停止、生の Git worktree 管理を行わない。例外は 1 つだけで、`herdr-issue-pr-workflow` は自身が作成して一度も委譲していない `ui-tester` ペインを、完了時に `herdr pane close <pane-id>` で閉じる（[herdr-issue-pr-workflow](../herdr-issue-pr-workflow/SKILL.md#completion)）。
- ワークスペース境界を越えてエージェントを直接起動したりプロンプトを送ったりしない。まず辺を分類するラッパー、`herdr/scripts/worktree-team-start.sh`、または `herdr/scripts/start-agy.sh` を使い、`scope-reject` なら迂回や再試行をせず停止する（[Scope intent and intended crossings](#scope-intent-and-intended-crossings)）。
