# 実機調査の logcat 手順

接続・フォロー・お気に入りからの遷移で不具合が出たときに、logcat で何を探すかをまとめた手順書です。
ログを**書く**ときの規約は [.ai/log_optimization_guidelines.md](../.ai/log_optimization_guidelines.md) にあります。

## 1. 先に知っておくこと

**調査にはデバッグビルドを使います。** リリースビルドでは、[3 章](#3-目的別キーワード)のキーワードのうち、`[FlutterError]` と `[PlatformDispatcher.onError]` しか出ません。

| コードでの書き方 | デバッグビルドの logcat | リリースビルドの logcat |
|---|---|---|
| `appDebugLog` / `appDebugLogLazy` | 出る | 出ない |
| `appErrorLog` | 出る（`[name] 文言: 例外`） | 出ない |
| `developer.log` / `log`（`dart:developer`） | **出ない**（DevTools で見る） | 出ない |
| `kDebugMode` や `assert` で囲んでいない `debugPrint` | 出る | 出る |

- Dart のログは、すべて `flutter` タグに出ます。クラスは、本文の先頭にある `[SelectScreen]` のような `[クラス名]` で見分けます。
- アプリの Kotlin コードで `Log.*` を使っているのは、読み上げ機能だけです。接続・フォロー・お気に入りのログには含まれません。

## 2. 基本の手順

### 2.1 ログをファイルに残す

最初から絞り込まず、`flutter` タグを丸ごと保存してから検索します。絞り込みながら取ると、2 行目以降の例外の文言やスタックトレースが消えるためです。

```bash
# リポジトリのルートで実行する。端末が 1 台だけ見えていることを確認する
adb devices

# 古いログを消してから、記録を始める（Ctrl+C で終了）
mkdir -p .local
adb logcat -c
adb logcat -v time -s flutter > .local/logcat.txt
```

`.local/` は git の対象外です。Windows では Git Bash で実行してください。PowerShell は、バージョンによってはリダイレクトで日本語が文字化けします。

### 2.2 保存したログを検索する

まず、[3 章](#3-目的別キーワード)の必須ログをまとめて拾います。`newComment:` は行数が多いので、ここには含めていません。受信が止まる不具合のときに、別に検索してください。

```bash
grep -nE 'startConnection\(|connect skipped\(|program tapped|favorite status refresh|Unexpected error during program fetch|FollowProgramRepository|ConnectionSupervisor|NdgrClient|LegacyCommentClient|SessionWsClient|FlutterError|PlatformDispatcher' .local/logcat.txt
```

次に、気になった行の前後を見ます。

```bash
grep -n -A 20 'falling back to WebSocket' .local/logcat.txt
```

### 2.3 画面で直接見る

再現しながら流れを見たいときは、`-e`（正規表現）で絞ります。保存用のコマンドとは別のターミナルで実行します。

```bash
# 接続の開始から失敗まで
adb logcat -v time -e 'startConnection|connect skipped|ConnectionSupervisor|NdgrClient|LegacyCommentClient|SessionWsClient|ProgramInfoResolver' -s flutter

# お気に入りからの遷移
adb logcat -v time -e 'favorite|FavoriteUserLiveChecker|startConnection|connect skipped' -s flutter
```

アプリが落ちたときは、クラッシュ用のバッファも取ります。

```bash
adb logcat -d -v time -b crash
```

## 3. 目的別キーワード

- **必須**: 不具合の報告に必ず含めるログです。
- **任意**: 必須ログで原因を絞れないときに見るログです。
- 「リリース」が ○ のものだけが、リリースビルドでも出ます。

### 接続開始

| 区分 | キーワード | リリース | わかること |
|---|---|---|---|
| 必須 | `[SelectScreen] startConnection(source=` | × | 接続を始めた。`source` は操作元（`submit` は入力欄の確定、`manual-button` は接続ボタン、`follow-program` はフォロー中の番組か自分の放送、`favorite-user` はお気に入り）。末尾が `=> false` なら開始できていない |
| 必須 | `[SelectScreen] connect skipped(source=` | × | 接続せずに戻った。`empty` は未入力、`status=` は別の接続が動作中、`lv parse failed` は番組 ID を読み取れなかった |
| 必須 | `[SessionWsClientAdapter] Resolved NDGR endpoint via programinfo API` | × | 番組情報を取得できた。`status` が `onAir` なら放送中、`ended` なら終了した番組 |
| 任意 | `[ProgramInfoResolver] response data keys:` | × | 番組情報の応答を受け取った（項目名だけが出る） |
| 任意 | `[ProgramInfoResolver] rooms[0] keys:` | × | 応答にコメントサーバーの情報が含まれていた |
| 任意 | `[ProgramInfoResolver] Resolved program info for` | × | 接続先の有無（`viewUri: present` / `absent`）と開始時刻 |

### 接続失敗とフォールバック

番組情報から接続先を得られないと、視聴 WebSocket に切り替えます。接続には、視聴ページにある認証つき URL を使います。

| 区分 | キーワード | リリース | わかること |
|---|---|---|---|
| 必須 | `falling back to WebSocket` | × | 番組情報での接続をあきらめて、視聴 WebSocket に切り替えた。続く文言が理由（`HTTP 404` や例外の型名） |
| 必須 | `watch page for the fallback:` | × | 切り替えのために視聴ページを読んだ結果。`resolved` なら認証つき URL を得られた。`notWatchable`（視聴できない）、`unavailable`（読めない）、`notFound`（404）なら、番組 ID だけの URL を試すが、サーバーに断られる見込み |
| 必須 | `No program has this ID` | × | 番組情報と視聴ページがどちらも 404 だった。視聴 WebSocket は試さない |
| 必須 | `[ConnectionSupervisor] status:` の `error=` | × | 接続の状態が変わった理由。値は [4 章](#4-logcat-に出ないものの調べ方)のエラーコード。`-> FAILED` なら、接続をあきらめた。読み方は「接続の状態の読み方」を参照 |
| 必須 | `[NdgrClient] NDGR request failed: HTTP` | × | NDGR のサーバーが 200 番台以外を返した。続く数字が HTTP ステータス。`phase` は、`head` がコメントの入口、`segment` がコメントの本体、`backward` が過去のコメント |
| 任意 | `[NdgrTimeshiftClient] NDGR timeshift request failed: HTTP` | × | 終わった番組のコメントを取得したときに、サーバーが 200 番台以外を返した |
| 必須 | `[NdgrClient] NDGR stream failed:` | × | NDGR の接続か受信が例外で終わった。続く文言は例外の型名だけ。`connected=false` なら受信を始める前、`true` なら受信の途中 |
| 必須 | `[LegacyCommentClient] Legacy websocket connect failed:` | × | 旧方式の接続に失敗した。続く文言は例外の型名だけ |
| 必須 | `[LegacyCommentClient] Legacy websocket stream failed:` | × | 旧方式の受信中に例外が起きた。続く文言は例外の型名だけ |
| 必須 | `[SessionWsClient] connect:` | × | 視聴 WebSocket の進み具合。下の「視聴 WebSocket の読み方」を参照 |
| 必須 | `[FlutterError]` / `[PlatformDispatcher.onError]` | ○ | 捕捉されなかった例外 |
| 任意 | `[WatchPageWebSocketUrlResolver] fetch failed:` | × | 視聴ページの取得に失敗した |
| 任意 | `[TimeshiftFetchStarter] Timeshift view URI unavailable:` | × | 終了した番組のコメントを取得できない理由（`notLoggedIn`、`notWatchable`、`timedOut` など） |
| 任意 | `[TimeshiftViewUriResolver] session failed:` | × | 終了した番組用の視聴 WebSocket で例外が起きた |
| 任意 | `[CommentPostWsConnector]` | × | コメント投稿用の接続に失敗した、または認証方法を切り替えた |

リリースビルドの `[FlutterError]` と `[PlatformDispatcher.onError]` のスタックトレースは、難読化されていて、そのままでは読めません。戻し方は [debug-info-policy.md](debug-info-policy.md) にあります。

#### 視聴 WebSocket の読み方

`[SessionWsClient] connect:` の行は、次の順に出ます。

1. `（ホスト名とパス） (mode=…, override=…)` — 接続を始めた
2. `channel ready` — つながった
3. `sending startWatching...` → `startWatching sent` — 視聴の開始を伝えた

`channel open failed:` は 2 に、`startWatching failed:` は 3 に失敗したことを表します。`cancelled, closing channel` は、つながるのを待つ間に停止や切断をしたときに出ます。

`mode=full` で、`startWatching sent` の後にコメントサーバーの接続先が届かず時間切れになると、`[ConnectionSupervisor] status:` の行に `error=SESSION_WS_TIMEOUT` が出ます。リリースビルドには出ないので、画面のエラーコードで確かめてください。

`mode` は接続の用途です。`full` はライブのフォールバック、`minimal` は終了した番組、`commentOnly` はコメント投稿です。`override=true` は視聴ページの認証つき URL を、`false` は番組 ID だけの URL を使ったことを表します。コメントを投稿しただけでも `connect:` が出るので、フォールバックかどうかは `mode` で判断してください。

### 受信と再接続

| 区分 | キーワード | リリース | わかること |
|---|---|---|---|
| 必須 | `[ConnectionSupervisor] status:` | × | 接続の状態が変わった。再接続の開始・成功・失敗がわかる。下の「接続の状態の読み方」を参照 |
| 必須 | `[NdgrClient] NDGR stream stalled:` | × | NDGR からデータが届かない時間が上限を超えたので、つなぎ直す。続く数字が届かなかった秒数 |
| 必須 | `[CommentScreen] newComment:` | × | コメント画面を開いている間に、チャットのコメントが届いた。途切れた時刻と再開した時刻から、受信が止まっていた時間がわかる |
| 任意 | `Resolved NDGR endpoint via programinfo API` の 2 回目以降 | × | 番組情報の取得からやり直して再接続した。最初の接続に失敗して、自動でやり直したとき（最大 3 回）も出る |
| 任意 | `[SessionWsClient] no ping for` | × | 視聴 WebSocket の `ping` が途絶えたので、切断として扱った。`mode` の意味は「視聴 WebSocket の読み方」を参照 |
| 任意 | `[SessionWsClient] disconnect: unknown reason=` | × | サーバーが、アプリの知らない理由で視聴 WebSocket を切断した。`=` の後が届いた理由（マスク済み、40 文字まで）。自動では再接続しない。`mode=commentOnly` なら投稿用の接続だけが切れ、受信は続く |

コメントの少ない番組では、受信が続いていても `newComment:` の間隔が空きます。受信が止まったかどうかは、`status:` と `stalled:` の行と合わせて判断してください。リリースビルドにはどちらも出ないので、画面の再接続回数を見ます。

#### 接続の状態の読み方

`[ConnectionSupervisor] status:` の行は、状態が変わるたびに 1 行だけ出ます。

```text
[ConnectionSupervisor] status: STREAMING_NDGR -> RECONNECTING (reconnects=0, firstConnectRetries=0, error=NDGR_STREAM_FAILED)
[ConnectionSupervisor] status: RECONNECTING -> STREAMING_NDGR (reconnects=1, firstConnectRetries=0)
```

| 状態 | 意味 |
|---|---|
| `IDLE` | 接続していない。止まった後に接続し直すと、いったんこの状態を通る |
| `CONNECTING_SESSION_WS` | 接続先を調べている。番組情報の取得と、視聴 WebSocket への切り替えを含む |
| `RESOLVING_ENDPOINTS` | 接続先がわかり、コメントサーバーにつないでいる |
| `STREAMING_NDGR` / `STREAMING_LEGACY` | NDGR / 旧方式でコメントを受信している |
| `RECONNECTING` | つなぎ直しを待っているか、試している |
| `STOPPED` / `ENDED` / `FAILED` | 利用者が止めた / 放送が終わった / 接続をあきらめた |

- `reconnects` は、受信を始めた後に、つなぎ直しを試した回数です。画面の `再接続:` と同じ値で、9 回試してもつながらなければ `FAILED` になります。成功しただけでは 0 に戻りません。つなぎ直した後、新しいコメントなどが届いてから 5 秒か、何も届かなくても 60 秒、接続が続くと 0 に戻ります。`-> RECONNECTING` の行には、これから試す回を含みません。
- `firstConnectRetries` は、受信を始める前の失敗をやり直した回数です（最大 3 回）。
- つなぎ直しに失敗しても、`RECONNECTING` のまま次を試す間は、この行は出ません。1 回ごとの失敗は、`[NdgrClient]` と `[LegacyCommentClient]` の行で確かめます。
- `error=NDGR_STREAM_FAILED` か `error=LEGACY_WS_FAILED` の直前に `[NdgrClient]` か `[LegacyCommentClient]` の行がなければ、サーバーが接続を閉じたか、1 回の試行の制限時間を超えています。

### フォロー

| 区分 | キーワード | リリース | わかること |
|---|---|---|---|
| 必須 | `[SelectScreen] follow program tapped:` | × | フォロー中の番組か自分の放送をタップした。直後に `startConnection(source=follow-program` か `connect skipped(` が続く |
| 必須 | `[FollowProgramRepository] Failed to fetch follow programs: HTTP` | × | フォロー中の番組一覧の取得が 200 以外で返った。続く数字が HTTP ステータス |
| 必須 | `[FollowProgramRepository] Error fetching follow programs:` | × | フォロー中の番組一覧の取得で例外が起きた。続く文言は例外の型名だけ（`SocketException` なら通信、`FormatException` なら応答の解析） |
| 必須 | `[FollowProgramRepository] Unexpected follow programs response:` | × | 応答は届いたが、番組の一覧が入っていなかった |
| 必須 | `[SelectScreen] Unexpected error during program fetch` | × | 番組一覧の更新中に想定外の例外が起きた |
| 任意 | `[MyProgramRepository]` | × | 自分の放送をどの経路で取得したか。`cache=Hit` / `cache=Miss` / `cache=Expire` は予備の経路のキャッシュの状態 |
| 任意 | `[MyProgramRepository] Error fetching own program from` | × | 自分の放送の取得で例外が起きた |

フォロー中の番組一覧の取得に失敗しても、画面には失敗の表示が出ず、0 件のときと同じ見た目になります。`[FollowProgramRepository]` の行がなければ、取得に成功して 0 件だったか、取得が終わっていないか、ログインしていません。一覧が空の間は 1 回の更新で最大 3 回試すので、同じ行が続くことがあります。

### お気に入りからの遷移

| 区分 | キーワード | リリース | わかること |
|---|---|---|---|
| 必須 | `[SelectScreen] favorite status refresh` | × | 放送状態の確認の `start`（登録人数）と `done`（放送中の人数）。`done` がなければ、確認が終わっていないか、終わる前に画面が閉じられた。お気に入りが 0 人なら、どちらも出ない |
| 必須 | `[SelectScreen] favorite program tapped:` | × | お気に入りの番組をタップした。直後に `startConnection(source=favorite-user` か `connect skipped(` が続く |
| 任意 | `[FavoriteUserLiveChecker]` | × | ユーザーごとの確認結果。`http=`、`rate-limited`、`on-air program=`、`(not on-air)` を見る |
| 任意 | `[FavoriteUserLiveChecker] Error checking broadcast status for favorite user` | × | 通信などの例外 |
| 任意 | `[FavoriteUserLiveChecker] Error parsing broadcast history for user` | × | 応答を解析できなかった |

正常なときは、次のように並びます。番組 ID などは伏せています。

```text
I/flutter (12345): [SelectScreen] favorite program tapped: programId=lv*********
I/flutter (12345): [ConnectionSupervisor] status: IDLE -> CONNECTING_SESSION_WS (reconnects=0, firstConnectRetries=0)
I/flutter (12345): [SelectScreen] startConnection(source=favorite-user, lv=lv*********) => true
I/flutter (12345): [ProgramInfoResolver] response data keys: [...]
I/flutter (12345): [ProgramInfoResolver] rooms[0] keys: [...]
I/flutter (12345): [ProgramInfoResolver] Resolved program info for lv********* (viewUri: present, ...)
I/flutter (12345): [SessionWsClientAdapter] Resolved NDGR endpoint via programinfo API (status: onAir)
I/flutter (12345): [ConnectionSupervisor] status: CONNECTING_SESSION_WS -> RESOLVING_ENDPOINTS (reconnects=0, firstConnectRetries=0)
I/flutter (12345): [ConnectionSupervisor] status: RESOLVING_ENDPOINTS -> STREAMING_NDGR (reconnects=0, firstConnectRetries=0)
I/flutter (12345): [CommentScreen] newComment: id=***, user=***, chars=12
```

## 4. logcat に出ないものの調べ方

### DevTools の Logging 画面（デバッグビルド）

`developer.log` の内容は、DevTools の Logging 画面に `name` ごとに出ます。`flutter run` で起動し、ターミナルに表示された DevTools の URL を開いてください。

| 調べたいこと | `name` | 主な文言 |
|---|---|---|
| NDGR の失敗の場所（例外の種類とスタックトレース）と、解析できなかったデータ | `NdgrClient` | `NDGR client connect failed`、`Failed to decode NDGR` |
| 旧方式の失敗の場所（例外の種類とスタックトレース） | `LegacyCommentClient` | `Failed to connect to legacy websocket.`、`Legacy websocket stream error.` |
| 無視した状態の変化と、切断の失敗 | `ConnectionSupervisor` | `Ignoring invalid transition:`、`Failed to disconnect` |
| 視聴 WebSocket の受信内容 | `SessionWsClient` | 受信した JSON（トークンなどは伏せて出る） |
| 番組情報が 404 か 400 のとき | `ProgramInfoResolver` | `Program info is HTTP 404, but the watch page says the program ended`（400 のときは数字が 400） |
| 終了した番組のコメント取得 | `NdgrTimeshiftClient` / `TimeshiftFetchController` | `Timeshift fetch failed`、`Timeshift event error:` |

### アプリの「デバッグモード」（リリースビルドでも使える）

設定画面の「デバッグ」にある「デバッグモード」をオンにすると、コメント画面に次の情報が出ます。

- ステータスバーを開いたとき: `最終受信:` の時刻と、`再接続:` の回数（つなぎ直した接続が安定すると 0 に戻る）
- 接続に失敗したときのメッセージ: `[code: …]` のエラーコードと `原因:`

エラーコードの意味は次のとおりです。

| コード | 失敗した場所 |
|---|---|
| `SESSION_WS_CONNECT_FAILED` | 視聴 WebSocket への接続 |
| `SESSION_WS_TIMEOUT` | 視聴 WebSocket で接続先を待つ間の時間切れ |
| `ENDPOINT_RESOLVE_FAILED` | コメントサーバーの接続先の取得 |
| `NDGR_STREAM_FAILED` | NDGR の接続または受信 |
| `LEGACY_WS_FAILED` | 旧方式の接続または受信 |
| `UNKNOWN_DISCONNECT_REASON` | サーバーが、アプリの知らない理由で視聴 WebSocket を切断した。届いた理由は、デバッグビルドの logcat の `[SessionWsClient] disconnect: unknown reason=` で確認する |

次のコードは、接続の失敗ではなく、つながなかった理由や終わった理由を表します。`[ConnectionSupervisor] status:` の `error=` にも出ます。

| コード | 意味 |
|---|---|
| `USER_STOPPED` | 利用者が止めた |
| `BROADCAST_ENDED` | 放送が終わった、または終わっていた |
| `PROGRAM_NOT_FOUND` | その番組 ID の番組がない |
| `LOGIN_REQUIRED` | 視聴にログインが必要 |
| `NOT_WATCHABLE` | 視聴が許可されていない |

## 5. 再現時のチェックリスト

再現する前:

- [ ] デバッグビルドを使っている。リリースビルドでしか起きないなら、そのことを記録し、「デバッグモード」をオンにした
- [ ] アプリのバージョンまたはコミット、端末の機種、Android のバージョンを控えた
- [ ] ログインしているかどうかと、回線の種類（Wi-Fi / モバイル）を控えた
- [ ] `adb logcat -c` でログを消してから、保存を始めた

再現している間:

- [ ] 操作した時刻と、画面に出たメッセージを控えた
- [ ] 操作元（入力欄 / 接続ボタン / フォロー / お気に入り）を控えた
- [ ] 放送中の番組か、終了した番組かを控えた

ログを見るとき:

- [ ] `startConnection(` が出て、`=> true` になっているか。出ていなければ `connect skipped(` の理由は何か
- [ ] `Resolved NDGR endpoint via programinfo API` と `falling back to WebSocket` のどちらに進んだか
- [ ] フォールバックしたなら、`[SessionWsClient] connect:` はどの段階で止まったか
- [ ] `[ConnectionSupervisor] status:` は、どの状態で止まったか。`error=` は何か
- [ ] `newComment:` が出ているか。途切れたなら、その時刻と、画面の `再接続:` の回数（1 以上なら、つなぎ直しているか、つなぎ直した直後）はどうか
- [ ] `[FlutterError]` か `[PlatformDispatcher.onError]` が出ていないか

## 6. 共有する前に伏せるもの

ログには、個人や番組を特定できる値が残ります。リリースビルドのログにも、捕捉されなかった例外の文言が出ます。Issue や PR に貼る前に、必要な行だけを抜き出し、次の値を `***` に置き換えてください。

| 伏せるもの | 出る場所の例 |
|---|---|
| 番組 ID | `programId=`、`lv=`、`on-air program=`、`[SessionWsClient] connect:` のパス、`Resolved program info for` |
| ユーザー ID、放送者 ID | `newComment:` の `user=`、`_currentBroadcasterId=`、`supplierUserId=` |
| コメントの本文 | `[CommentScreen] submitComment:`、`[CommentScreen] submitGiftOrNicoad:`、`[CommentInputBar] _send` |
| セッションの一部 | `[NiconicoAuthedHttpClient]` の `session=`（前後の数文字が残る） |
| サーバーの応答 | `response body (` の行 |
| URL の `?` 以降、Cookie、トークン | 例外の文言やスタックトレース |

DevTools の Logging 画面から写した内容も同じです。ログファイルを丸ごと添付しないでください。

## 7. この文書を直すとき

ログの文言を変えた PR では、この文書のキーワードも一緒に直します。3 章の表のキーワードがコードに残っているかどうかは、`test/logging/debug_log_policy_test.dart` が確かめます。4 章の文言は対象外なので、手で確かめてください。

変数を含むログは、`$` より前の固定部分をキーワードにしてください。`appErrorLog` の行は、`name` を `[ ]` で囲んで先頭に付けます。
