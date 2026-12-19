# AGENTS.md

agent-monitor は、ghostel と vterm で動く AI コーディングエージェント（Claude Code、Codex、agy）の状態を 1 つのダッシュボードにまとめる Emacs パッケージです。
ghostel を主、vterm を従の実装として扱います。
情報の集め方は README.md の「How it works」、ファイル構成は「Architecture」を参照してください。

メンテナーは、このリポジトリを `load-path` に入れて、日常的に使っている Emacs から直接読み込んでいます。
作業ツリーの変更は、メンテナーの Emacs にそのまま届きます。
以下の規則は、この前提から来ています。

## 1. 起動中の Emacs に影響を与えない

起動中の Emacs（メンテナーが使っている Emacs。以下「本体」）とは別のプロセスの Emacs は、次の 2 つのほかは起動しない。

- ERT とバイトコンパイルの `emacs -Q --batch`（4 章）
  - `-Q` を省かない。省くとユーザーの init が読まれ、`server-start` や各種タイマーが動き、本物の設定ディレクトリにも触れる。
- 4 章の sandbox（GUI 版 Emacs）

次は実行しない。

- `open -a Emacs`
- `--batch` の無い `emacs` と `/Applications/Emacs.app/Contents/MacOS/Emacs`（sandbox のスクリプトを除く）
- `emacs --daemon`
- `emacsclient -c`、`emacsclient -t`、`emacsclient --create-frame`
- `-s` の無い `emacsclient`。本体につながる。

本体にコードを評価させない。本体への反映は、ユーザーが行う（6 章）。
- `.elc` をリポジトリに残さない。
  - `load-prefer-newer` の既定値は nil なので、古い `.elc` が残ると、メンテナーの Emacs はそちらを読み込む。
  - `.gitignore` に入っているため、`git status` には出ない。
  - バイトコンパイルは、出力先を一時ファイルにする。

    ```sh
    emacs -Q --batch -L . \
      --eval '(setq byte-compile-dest-file-function (lambda (_) (make-temp-file "vai" nil ".elc")))' \
      -f batch-byte-compile agent-monitor-*.el
    ```

- 本物のエージェントのデータに書き込まない。
  - 対象は `~/.claude*`、`~/.codex*`（`hooks.json` を含む）、`~/.gemini`、`~/.cursor`、`~/.local/share/opencode`、`~/.emacs.d` など。
  - テストは `make-temp-file` で作った場所だけを使い、終わったら削除する。`CODEX_HOME` などの環境変数も、一時ディレクトリに向ける。
  - 例外は、ユーザーが指示して sandbox で本物のエージェントを動かすときだけ（4 章）。

## 2. 実装前に、Emacs 標準や他パッケージへの影響を調べて報告する

機能の追加や仕様の変更では、コードを書く前に次の点を調べる。
そのうえで結果をユーザーに報告し、進めてよいかの判断を仰ぐ。

調べること：

- グローバルな状態を変えるか。
  - 対象：グローバルな hook、`advice-add`、他パッケージの変数や keymap、`display-buffer-alist`、グローバルなマイナーモード、タイマー。
  - 変えるなら、バッファローカルや、このパッケージのバッファに限った方法で代わりにならないか。
- 他パッケージのバッファ（特に、エージェントが動いていない普通の vterm バッファ）の挙動が変わるか。
- 再描画、コマンドループ、プロセスフィルタの中で動く処理か。動くなら、その負荷とエラー時の挙動。
- 同期的な外部プロセス呼び出し（`call-process` など）を増やすか。増やすなら、Emacs が固まる時間の見積もり。
  - 収集は非同期（`make-process`）が原則。
- ユーザーの設定（`display-buffer-alist` など）とどう干渉するか。どちらが優先されるか。
- Emacs 標準の関数を使う場合は、ドキュメントだけで判断せず、ソースで実際の挙動を確かめる。
  - ソースの場所：`/Applications/Emacs.app/Contents/Resources/lisp/`

報告では、確認済み、推測、未確認を区別して書く。

## 3. 互換性とコーディング規約

- 対応する Emacs の下限は 27.1（`agent-monitor.el` の `Package-Requires`）。
  - 27.1 にない関数は使わない。
  - 新しい Emacs で廃止予定になった書き方（`when-let` など）も避ける。
- 全ファイルの 1 行目に `lexical-binding: t` を付ける。
- 内部 API（`window--display-buffer` のような `--` 付きの関数）より、公開 API を優先する。
- 内部の名前は `agent-monitor-<file>--` で、外部に公開する名前は `agent-monitor-<file>-` で始める。
- バイトコンパイルで警告を出さない。
- キー割り当て、`defcustom`、利用者から見える挙動を変えたら、README.md も更新する。

## 4. テスト

テストは 2 段で行う。

- ERT（batch）：ユーザーの設定に左右されない回帰テスト。変更のたびに全ファイルを実行する。
- sandbox（GUI 版 Emacs）：ERT では確かめられない挙動の確認。再描画、window change hook、フレームやウインドウの操作、ghostel / vterm の中での動き、本物のエージェントとの組み合わせ。

確認は ghostel を先に行い、vterm は追随させる。

### 4.1 ERT

```sh
for t in test/*-test.el; do
  emacs -Q --batch -L . -l ert -l "$t" -f ert-run-tests-batch-and-exit
done
```

結果はファイルごとに見て、全ファイルに `Ran N tests` の行があることを確かめる（読み込みで失敗したファイルは、テストが 0 件のまま終わる）。

batch モードの落とし穴：

- 再描画が起きないので、`window-buffer-change-functions` などの window change hook は発火しない。テストでは hook を `run-hook-with-args` で直接呼び、実際の発火は sandbox で確かめる。
- 名前が空白で始まるバッファは、`window-prev-buffers` に記録されない。ウインドウ履歴を使うテストでは、空白で始まらない名前にする。
- `cl-defstruct` のアクセサはインライン化されるので、`cl-letf` で差し替えても効かない。本物の struct を `make-agent-monitor-session` で作って渡す。

### 4.2 sandbox

sandbox は、本体と分けた GUI 版 Emacs である。普段の設定一式（`~/.emacs.d`）を読み、agent-monitor はこのリポジトリの作業ツリー（`~/src/emacs-agent-monitor`）から読み込まれる。
起動は次のスクリプトだけを使い、バックグラウンドで実行する。名前はテーマを表す短い英数字にする。

```sh
~/.emacs.d/bin/emacs-sandbox <名前>
```

スクリプトは `~/.emacs.d-sandbox/<名前>` に `~/.emacs.d` の worktree（ブランチ `sandbox/<名前>`）を作り、そこを `--init-directory` にして起動する。`states/` は空で作り、server の socket は `~/.emacs.d-sandbox/<名前>/run/emacs/server` に置く。`HOME` は変えない。

- 起動後は socket ができるまで待つ。
- 操作は次の形で送る。`load`、`setq`、フレームの操作を含め、確認に必要な評価をしてよい。

  ```sh
  /Applications/Emacs.app/Contents/MacOS/bin/emacsclient -s ~/.emacs.d-sandbox/<名前>/run/emacs/server --eval '<式>'
  ```

- sandbox の中から `emacsclient` を同期で実行させない（`shell-command-to-string` など）。sandbox が自分の server に応答できず止まる。子プロセスから試すときは `start-process` を使う。
- 長い文字列や大きな結果は、`make-temp-file` で作ったファイルに書かせてから読む。
- 終わったら `--eval '(kill-emacs)'` を送って止め、worktree とブランチを消す。止めて消すのは、自分が起動した sandbox だけにする。

  ```sh
  git -C ~/.emacs.d worktree remove --force ~/.emacs.d-sandbox/<名前>
  git -C ~/.emacs.d branch -D sandbox/<名前>
  ```

  - `--force` は symlink を消すだけで、本体の `elpa/` などは消えない。
  - `~/.emacs.d` の worktree のファイルを確認のために変えてもよいが、main へはマージしない。
- 本体と共有するのは、symlink した `elpa/`、`eln-cache/`、`dict/`、`info/`、`mac-ime/`、`cl-docs/`、`notes` である。これらに書き込まない。
- 普段の設定を読むので、結果がユーザーの設定に左右されることがある。設定に依らない性質は ERT で確かめる。
- 本物のエージェント（Claude Code、Codex、agy）を動かすのは、ユーザーが指示したときだけにする。
  - transcript や会話が本物のデータに書き込まれるので、何が増えたか（ファイル、会話の ID）を報告する。
  - `claude` と `codex` はシェル関数で止められている。`claude-personal` などの環境のコマンドを使う。

## 5. コミット

- コミットは、ユーザーに頼まれたときだけ行う。push も同様。
- コミットの前に、差分（`git diff --cached`）に秘密情報が含まれていないことを確かめる。
  - API キー、トークン、パスワード、認証情報ファイル
  - 個人のメールアドレス、ユーザー名入りの絶対パス（`/Users/<name>/...`）
  - 本物のエージェントの transcript、プロンプト、セッション ID の写し。テスト用のデータは架空の内容で作る。
  - `.claude/settings.local.json` などのローカル設定ファイル
  - 見つかったらコミットせず、ユーザーに報告する。
- メッセージは英語で書く。既存のコミットに合わせて、1 行目は変更内容を表す文（ピリオドで終える）にし、本文に理由と挙動を書く。

## 6. Emacs を再起動せずに反映する方法を示す

変更を報告するときは、メンテナーが起動中の Emacs に反映する方法を具体的に示す。
変更の種類によって、必要な手順が違う。

| 変更の種類 | 反映方法 |
|---|---|
| 関数（`defun`）だけ | 変えた関数ごとに、定義の中で `C-M-x`（`eval-defun`）を押す。または、変えたファイルごとに `M-x load-file` で読み直す。 |
| 複数の関数、新しい変数や関数 | 変えたファイルごとに `M-x load-file`。依存されている側（`agent-monitor-data.el` など）から先に読む。 |
| 既存の `defvar` / `defcustom` の初期値 | `load-file` では上書きされない。その定義の中で `C-M-x` を押すと、新しい初期値になる。ただし `C-M-x` は、ユーザーが設定した値も上書きする。ユーザーが設定している `defcustom` なら、設定ファイルのその行も評価し直すよう案内する。`defface` も同様。 |
| keymap（`agent-monitor-dashboard-mode-map` など） | `defvar` なので `load-file` では更新されない。keymap の定義の中で `C-M-x` を押してから、ダッシュボードを開き直す。 |
| メジャーモードのセットアップ（バッファローカルな hook やタイマー） | ファイルを読み直したあと、`*agent-monitor*` を `C-x k` で閉じて `M-x agent-monitor` で開き直す。 |
| グローバルなマイナーモード（`agent-monitor-osc-mode` など）の有効化処理 | ファイルを読み直したあと、モードを一度無効にしてから有効にし直す。 |
| vterm バッファに一度だけ付ける設定（`agent-monitor-data--track-windows` など） | 付いた後のバッファには、新しい設定が反映されない。必要なら、何が反映されないかを報告で明記する。 |

再起動しないと反映できない変更なら、その理由を報告に書く。
