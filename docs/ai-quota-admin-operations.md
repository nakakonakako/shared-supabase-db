# AI quota 開発者例外の管理

この仕組みは `developer_user_ids`（最大2アカウント）の追加・削除・全解除専用。各操作は手動起動し、対象の既存 `development-db-apply` / `production-db-apply` Environment の承認を通る。migration apply workflow と資格情報は別である。main の最新コミット、Environment の承認と main 限定、接続先 project ref、DB 内 identity marker を照合し、不一致なら停止する。例外は OCR・チャット・CSV 列推定の日次 user/global 上限と未知利用ブレーカーを除外し、緊急停止・同時実行・月次計測費用上限は維持する。対象ユーザーの AI 利用は日次集計にも含まれない。

## 前提と権限

- この PR のマージは hosted DB を変更しないが、新 migration が未適用の間、shared inventory の `IN_SYNC` を必要とするアプリ配信 gate は停止する。Dev と本番の migration plan を別々に確認し、各環境の適用は別途明示承認する。適用と Reader postflight は既存の protected workflow に従う。
- migration は `ai_quota_admin_login` と NOLOGIN owner、固定関数、監査表を作る。ログインには関数実行権限だけを与え、設定表・監査表や Auth 表の直接権限は与えない。owner の設定表権限は必要な列に限る。Auth 妥当性のため postgres 所有の固定 `SECURITY DEFINER` 関数が限定照会する。一般 API ロールと backend に公開しない。
- 新ログインのパスワードは migration で設定しない。適用後、各Environmentに専用Secret `DEV_AI_QUOTA_ADMIN_PASSWORD` / `PROD_AI_QUOTA_ADMIN_PASSWORD` を別途承認して登録し、`Provision AI quota admin password` をmainから手動実行する。英数字・ピリオド・アンダースコア・ハイフンのみ32〜128文字のランダム値を使う。入力・コマンド引数・ログに値を置かない。既存Writer Secretは専用bootstrap workflow内でのみ使用し、専用ログインには付与しない。
- Environment の main 限定・必須レビュー・管理者バイパス無効を維持する。設定を変えず読み取り専用で確認する。workflow は保護が欠けると停止する。承認前に実行概要の target、operation、新しい値の指紋を確認する。`expected_fingerprint` が空の場合、承認時点の現在値は表示されず、承認したjobが読み取った値から変更する（その間に値が変わればDBが拒否する）。入力UUIDは Actions の実行入力に残るため、閲覧権限を制限する。
- 対象 UUID は小文字の標準形式で、該当DBの確認済み・ログイン済み・非匿名・未削除・停止されていない Auth ユーザーである必要がある。メール等はログに出さない。承認者は対象アカウントを別の信頼できる経路で確認する。UUID のSHA-256は秘密化ではない。

## Dev 検証から本番への手順

1. Dev migration plan、別途承認された migration 適用・Reader postflight を実施し、専用資格情報を別途承認して設定する。migration の事前条件や適用成否は hosted 環境で未検証である。失敗時は中止し調査する。
2. main から `DB check (Reader only)` を `target=dev` で手動実行する。Dev Reader とDB marker・migration履歴・両アプリ契約を読み取り専用で確認し、履歴が`IN_SYNC`ならquota/管理権限も確認する。job summaryで`IN_SYNC`と`AI quota integrity: PASS`を確認する。既存の破壊的な隔離SQLテストは hosted DB では実行しない。このチェックは設定値や実際のOCR動作を確認しない。
3. `Manage AI quota developer exception` を Dev で `add` にして対象UUIDを指定し、承認する（承認は1回、1回の実行で1アカウント）。`expected_fingerprint` は空でよい。更新は行ロック・事前値照合・アカウント確認・更新後確認・監査記録を同一トランザクションで行う。コミット後、同じjobが当該runの監査記録と現在値を照合し、結果をjob summaryに出す。`verified:` が出れば追加の `preview` / `audit` は不要。実際のAI動作はDevで確認する。1件外すときは `remove` に対象UUIDを、全件外すときは `clear` を同様に実行する。確認済みの状態からの変更に限定したい場合だけ、先に `preview` を実行してその集合指紋を `expected_fingerprint` に指定する（承認は2回になる）。

   `preview` は「集合指紋・件数・各アカウントの指紋（並べ替え済み）」を返す。集合指紋は各アカウントの指紋を並べ替えて連結した値のSHA-256で、0件なら `none`。1件だけのときも集合指紋はそのアカウントの指紋とは異なる。`20261130090000` より前に確認した指紋は `expected_fingerprint` に使えない。
4. Dev の結果をレビュー後、本番の migration plan、別途承認された適用・Reader postflight、専用資格情報設定を実施する。対象本番アカウントを独立に確認し、本番の `add` を承認する。両環境の UUID が同一とは仮定しない。
5. GitHub Actions の実行履歴とDB監査記録を照合する。`audit` に元の run ID を指定すると操作・actor・前後指紋を参照できる。DB記録と更新は原子的だが、actor/run ID は専用資格情報を使うクライアントから渡されるため、GitHub実行履歴との照合が必要。資格情報を持つ管理者からの偽装やDB管理者による改変に対する改ざん防止ログではない。

結果不明・接続切断時、または `change was committed but verification failed` で失敗した場合は再試行せず、同じ run ID の `audit` と新しい `preview` を照合して確定する。同じrunのRe-runは、監査表のrun ID重複によりDBが拒否する。対象が不正、状態が変わった、監査が見つからない、または確認できない場合は停止して調査する。これらの操作を実行する前に個別の承認を得る。

## パスワード初期設定・再設定

Devと本番それぞれ同じ順序で独立に行う。各DB変更、Secret登録、例外設定はそれぞれ事前承認を得る。

1. 対象環境のReader migration planを確認し、別途承認された既存Writer applyとReader postflightを完了する。失敗・不明・identity不一致なら停止する。
2. 対象の既存apply Environmentに、その環境専用の新しいSecretを安全に登録する。Secretの登録自体はEnvironmentレビューを発生させないため、事前に別途承認を得る。値は安全な管理経路で発行し、ログ・入力欄・シェル履歴に記録しない。
3. `Provision AI quota admin password` をmainから対象を選び手動実行し、対象Environmentで承認する。workflowは最新main、Environment保護、Writer接続設定、同一接続でDB markerとpostgresのCREATEROLE・対象roleへのADMIN OPTION・対象role属性を検査する。libpqの `PQencryptPasswordConn` でSCRAM verifierを生成し、平文ではなくverifierを `ALTER ROLE` に渡す。DBログにverifierが残る可能性があり、verifierも機密としてDBログのアクセスを制限する。管理ロールや権限は追加しない。superuser以外には両権限が必要。新migrationでのロール作成者へのADMIN OPTIONはPostgreSQL 17の通常動作だが、hosted上では未確認であり、権限不足なら変更前に停止する。
4. 同じworkflowが専用ログインによる別接続でパスワード認証とDB identityを確認する。失敗やタイムアウトは更新済みか不明として扱い、再試行しない。失敗時はSecretと対象環境、実行履歴を管理者が確認する。復旧の再設定には新たな承認が必要。以前のSecretを上書きした場合、以前の接続は使えなくなる可能性がある。
5. 対象アカウントを確認し、`add`を手動実行・Environment承認する。job summaryの`verified:`を確認してから、対象環境のOCR動作を確認する。不一致・エラー・結果不明なら停止し、auditとpreviewで確認する。

パスワード再設定は手順2〜4を再度行う。Dev完了後に本番も別途計画・承認し、同じ順序を繰り返す。workflowは失敗時にDBエラー本文や資格情報を表示しない。再設定時は一時的にアカウント管理workflowが使えなくなる可能性がある。対象アカウントのOCR例外はパスワード変更では切り替わらない。


## 初期設定結果が不明な場合

失敗したProvision workflowは自動で再実行せず、Secretと対象環境、実行履歴を調査する。`password_update=not_attempted`は変更前の停止であり、原因を直して再承認のうえ再実行できる。`unknown`または`confirmed`の後の失敗は、パスワードが変更済みの可能性がある。再実行は別途承認する。認証エラーはSecret不一致、接続障害、Poolerの認証キャッシュを区別せず、未変更の証明にはならない。

Provisionの診断は固定の `stage` と `password_update` のみ記録する。`not_attempted` はALTER送信前、`unknown` はALTER送信後に結果を確定できない状態、`confirmed` はALTER成功応答を受信した状態である。プロセス中断等で段階メッセージがない場合も結果不明として扱う。秘密、verifier、DBエラー本文は出力しない。接続失敗はPoolerの認証失敗とネットワーク障害を区別しない。

## Devアプリ用backendログインの接続準備

Devの `ai_quota_backend` に既存パスワードが設定されているか、また保管場所は未確認。Admin用ログインやWriterの接続成功はbackend用パスワードの存在を示さない。既存のDev backend専用パスワードを安全に取得できる場合は、その値を使う。Writer、Admin、Prodの資格情報をアプリに流用しない。

`pg_roles.rolpassword` は常にマスクされ、別の値による認証失敗も「未設定」と「別のパスワードが設定済み」を区別しない。既存パスワードを上書きせず自動で初期化できる方法は未確立。Supabase Hostedの `postgres` は非superuserであり、隔離PostgreSQLでは `pg_authid` の強いロックが非superuserで拒否され、superuserに昇格した場合だけ確認と初期設定が成功した。この隔離テストの成功はHostedの動作を示さない。Hostedでのカタログ参照やロックの権限は未確認であり、権限を拡大しない。承認済みのHosted DB状態確認経路については管理者に相談する。

既存値を取得できない場合、既存利用者への影響を調べたうえで、既存パスワードを失効させ得る再設定を別途明示承認する必要がある。初期設定とは断定せず、再設定として扱う。

**DBログ:** SCRAM verifierは機密情報であり、パスワード設定SQLのサーバー側SQL文・監査ログに残る可能性がある。変更前にDevのDBログ設定、閲覧・転送できる主体、保持期間と削除方針を承認済みの管理者が確認し、必要最小限のアクセスと適切な保持方針を確保する。設定・権限・保持方針が不明または不適切なら変更しない。GitHub ActionsのマスクはDB側ログを保護しない。


### 明示的なDev backendパスワード再設定

`Reset Dev AI quota backend password` はDevと `ai_quota_backend` のみを対象に、既存値の有無を判定せず、対象パスワードを再設定する。**成功すると以前のパスワードは新規認証に使えなくなる。** 既存の接続は即時切断されるとは限らず、Poolerの認証キャッシュによって新旧の挙動が一時的に一致しない可能性がある。対象はOCR、チャット、CSV列推定であり、古い設定のアプリは再接続時にAI利用が失敗する。古い値での繰り返し接続はPoolerの認証制限を招き得る。利用者やバックグラウンドジョブを把握・周知し、切替順と停止時間を計画する。リポジトリ検索で他端末や外部サービスの不存在は証明できない。

環境確認と運用上の影響確認、DB変更、Secret登録、ローカル配置はそれぞれ別途承認が必要。PRの作成・マージではこれらは行わない。新しい値は専用Secret `DEV_AI_QUOTA_BACKEND_PASSWORD` に限り、WriterやAdmin、Prodの値を流用しない。Workflowは既存 `development-db-apply` のレビュー、最新main SHA、Dev project refとDB identity、Writerの `CREATEROLE` と対象ロールへの `ADMIN OPTION`、対象ロール属性を確認し、不一致なら変更前に停止する。非superuserでも両権限があればPostgreSQL 17上は変更可能だが、Hostedで対象roleへの現行 `ADMIN OPTION` は未確認。権限不足時は拡大せず停止する。パスワード以外のロール属性や権限は変更しない。

1. [DBログ]の条件を確認し、既存利用者と切替手順を調査する。別のロール変更や管理操作と重ならないよう調整する。GitHub Environmentの保護設定や参照可能なSecretの管理者も確認する。
2. パスワードマネージャで英数字・ピリオド・アンダースコア・ハイフンのみの32〜128文字のランダム値を一度生成して安全に保管し、承認後に同じ値をGitHubのDev Environment `DEV_AI_QUOTA_BACKEND_PASSWORD` に登録する。GitHubのSecret登録にはEnvironmentレビューがない。コマンド引数、チャット、ログに値を出さない。
3. 承認後にmainからworkflowを手動起動し、確認欄へ `reset-dev-ai-quota-backend` を指定する。Environment承認時もDev、対象ロール、既存値の失効、利用者への影響を確認する。成功時は同一Secretでの別接続によるパスワード認証とDev identityも検証する。
4. `password_update=not_attempted` は変更前の失敗、`unknown` は変更結果不明、`confirmed` は変更済みで認証検証が未完了の可能性を示す。失敗や接続断の後に自動で再設定を繰り返さない。特に `confirmed` 後の認証失敗は、Poolerのキャッシュによる一時失敗と他の接続・認証失敗を区別できず、旧値が有効という証拠ではない。原因を確認し、再設定が必要な場合は改めて承認する。
5. ローカルの `.env.ai-quota` にはパスワードマネージャに保管した**同じ値**を安全なエディタで直接入力する。変更直後のPoolerキャッシュや既存接続を考慮し、利用者の切替と復旧を確認する。

ローカル接続の準備は、対象のDev専用パスワードの利用が確認できた後、別途承認して行う。

1. receipt-managerの `backend/.env.ai-quota` を所有者限定 `0600` で用意し、Dev専用パスワードを安全なエディタで直接入力する。`AI_QUOTA_DB_HOST` はDev Session Pooler、`AI_QUOTA_DB_PORT=5432`、`AI_QUOTA_DB_NAME=postgres`、`AI_QUOTA_DB_USER=ai_quota_backend.irgahixsuvtopiwmtkku`、`AI_QUOTA_DB_PASSWORD` はDev backend専用の値、`AI_QUOTA_DB_SSLROOTCERT` はローカルで読めるCAの絶対パスとする。Git管理しない。`AI_QUOTA_ENV_FILE` で別の保護ファイルも指定できるが、通常のworktree setupはquotaファイルやCAを自動リンクしない。
2. DevのSupabase DashboardでSession Poolerの接続先を再確認し、CA証明書を取得して保護されたローカルディレクトリに配置する。
3. `psql` の対話式パスワード入力、`sslmode=verify-full`、実際のCAパスで読み取り専用の `BEGIN TRANSACTION READ ONLY; SELECT current_user; COMMIT;` だけを実行する。パスワードをコマンド引数や `.pgpass` に記録せず、エラー本文を共有・記録しない。出力の `current_user` が `ai_quota_backend` であることを確認する。手入力のpsql認証成功だけではdotenvに保存した値との一致までは証明できない。OCRやquota RPCは呼ばない。
4. receipt-managerを再起動し、quota設定不在のログが消えたことを確認する。設定後の別要因による接続失敗やOCR動作は別途検証する。

読み取り専用接続確認例。CAの絶対パスだけ実際のDev用ファイルに置き換え、パスワードは表示されない対話プロンプトで入力する。

```sh
psql -X -W "host=aws-1-ap-northeast-1.pooler.supabase.com port=5432 dbname=postgres user=ai_quota_backend.irgahixsuvtopiwmtkku sslmode=verify-full sslrootcert=<Dev用CAの絶対パス>" -c 'BEGIN TRANSACTION READ ONLY; SELECT current_user; COMMIT;'
```
