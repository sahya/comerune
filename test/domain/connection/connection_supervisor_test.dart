import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/domain/connection/connection_attempt_time_budget.dart';
import 'package:comerune/domain/connection/session_ws_client.dart'
    as session_impl;
import 'package:comerune/domain/connection/connection_clients.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/connection/legacy_comment_client.dart'
    as legacy_impl;
import 'package:comerune/domain/connection/ndgr_stall_detector.dart';

import '../../helpers/fake_legacy_web_socket.dart';
import '../../helpers/fake_session_ws_channel.dart';
import '../../helpers/recording_settings_store.dart';

void main() {
  group('ConnectionSupervisor', () {
    test('status code mapping remains stable', () {
      expect(
        ConnectionStatus.values.map((ConnectionStatus status) => status.code),
        <String>[
          'IDLE',
          'CONNECTING_SESSION_WS',
          'RESOLVING_ENDPOINTS',
          'STREAMING_NDGR',
          'STREAMING_LEGACY',
          'RECONNECTING',
          'STOPPED',
          'ENDED',
          'FAILED',
        ],
      );
    });

    test('error code mapping remains stable', () {
      expect(
        ConnectionErrorCode.values.map((ConnectionErrorCode code) => code.code),
        <String>[
          'LV_PARSE_FAILED',
          'SESSION_WS_CONNECT_FAILED',
          'SESSION_WS_TIMEOUT',
          'ENDPOINT_RESOLVE_FAILED',
          'NDGR_STREAM_FAILED',
          'LEGACY_WS_FAILED',
          'SPEECH_VOICEVOX_FAILED',
          'USER_STOPPED',
          'BROADCAST_ENDED',
          'PROGRAM_NOT_FOUND',
          'LOGIN_REQUIRED',
          'NOT_WATCHABLE',
          'UNKNOWN_DISCONNECT_REASON',
        ],
      );
    });

    test('isRetryable classifies transient vs terminal errors', () {
      // 再試行で回復し得るエラー: ネットワーク/サーバ側の一時的要因
      expect(ConnectionErrorCode.sessionWsConnectFailed.isRetryable, isTrue);
      expect(ConnectionErrorCode.sessionWsTimeout.isRetryable, isTrue);
      expect(ConnectionErrorCode.endpointResolveFailed.isRetryable, isTrue);
      expect(ConnectionErrorCode.ndgrStreamFailed.isRetryable, isTrue);
      expect(ConnectionErrorCode.legacyWsFailed.isRetryable, isTrue);
      expect(ConnectionErrorCode.speechVoicevoxFailed.isRetryable, isTrue);

      // 再試行では状況が変わらないエラー
      expect(ConnectionErrorCode.lvParseFailed.isRetryable, isFalse);
      expect(ConnectionErrorCode.userStopped.isRetryable, isFalse);
      expect(ConnectionErrorCode.broadcastEnded.isRetryable, isFalse);
      expect(ConnectionErrorCode.programNotFound.isRetryable, isFalse);
      expect(ConnectionErrorCode.loginRequired.isRetryable, isFalse);
      expect(ConnectionErrorCode.notWatchable.isRetryable, isFalse);

      // 手動では再接続できるが、自動ではやり直さないエラー（Issue #1037）
      expect(ConnectionErrorCode.unknownDisconnectReason.isRetryable, isFalse);
    });

    test('wifi indicator mapping remains stable for all statuses', () {
      expect(ConnectionStatus.idle.usesGreenWifiIcon, isFalse);
      expect(ConnectionStatus.connectingSessionWs.usesGreenWifiIcon, isTrue);
      expect(ConnectionStatus.resolvingEndpoints.usesGreenWifiIcon, isTrue);
      expect(ConnectionStatus.streamingNdgr.usesGreenWifiIcon, isTrue);
      expect(ConnectionStatus.streamingLegacy.usesGreenWifiIcon, isTrue);
      expect(ConnectionStatus.reconnecting.usesGreenWifiIcon, isTrue);
      expect(ConnectionStatus.stopped.usesGreenWifiIcon, isFalse);
      expect(ConnectionStatus.ended.usesGreenWifiIcon, isFalse);
      expect(ConnectionStatus.failed.usesGreenWifiIcon, isFalse);
    });

    test('backoffDelayForAttempt returns exponential seconds and jitter', () {
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              ndgrViewApiUri: Uri.parse(
                'https://example.com/api/view/v4/stream',
              ),
            ),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
        jitterProvider: (int attempt) => Duration(milliseconds: attempt * 10),
      );
      addTearDown(supervisor.dispose);

      expect(
        supervisor.backoffDelayForAttempt(1),
        const Duration(seconds: 1, milliseconds: 10),
      );
      expect(
        supervisor.backoffDelayForAttempt(2),
        const Duration(seconds: 2, milliseconds: 20),
      );
      expect(
        supervisor.backoffDelayForAttempt(5),
        const Duration(seconds: 8, milliseconds: 50),
      );
      expect(
        supervisor.backoffDelayForAttempt(9),
        const Duration(seconds: 30, milliseconds: 90),
      );
      // Beyond array length → clamps to last value.
      expect(
        supervisor.backoffDelayForAttempt(10),
        const Duration(seconds: 30, milliseconds: 100),
      );
    });

    test('rejects invalid transition methods from idle', () async {
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              ndgrViewApiUri: Uri.parse(
                'https://example.com/api/view/v4/stream',
              ),
            ),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      final bool reset = supervisor.resetToIdle();
      expect(reset, isFalse);
      expect(supervisor.status, ConnectionStatus.idle);

      final bool ended = supervisor.endBroadcast();
      expect(ended, isFalse);
      expect(supervisor.status, ConnectionStatus.idle);
    });

    test('resetToIdle succeeds from ended', () async {
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              ndgrViewApiUri: Uri.parse(
                'https://example.com/api/view/v4/stream',
              ),
            ),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);

      final bool ended = supervisor.endBroadcast();
      expect(ended, isTrue);
      expect(supervisor.status, ConnectionStatus.ended);

      final bool reset = supervisor.resetToIdle();
      expect(reset, isTrue);
      expect(supervisor.status, ConnectionStatus.idle);
    });

    test('startConnection works from FAILED and resets diagnostics', () async {
      final Uri firstUri = Uri.parse(
        'https://example.com/api/view/v4/stream/1',
      );
      final Uri secondUri = Uri.parse(
        'https://example.com/api/view/v4/stream/2',
      );
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: firstUri),
          SessionEndpoints(ndgrViewApiUri: secondUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient(
        connectResults: <bool>[true, false, true],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);

      final bool stalledReconnected = await supervisor.onNdgrStreamStalled();
      expect(stalledReconnected, isTrue);
      expect(supervisor.reconnectCount, 2);

      supervisor.recordReceivedAt(timestamp: DateTime(2026, 1, 1));
      final bool failed = supervisor.fail(ConnectionErrorCode.ndgrStreamFailed);
      expect(failed, isTrue);
      expect(supervisor.status, ConnectionStatus.failed);
      expect(supervisor.canStartConnection, isTrue);

      final bool restarted = await _startAndDrain(supervisor);
      expect(restarted, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(supervisor.reconnectCount, 0);
      expect(supervisor.lastError, isNull);
      expect(supervisor.lastReceivedAt, isNull);
      expect(ndgrClient.connectedUris.last, secondUri);
    });

    test(
      'retryConnectionFromTerminal resets diagnostics and reconnects',
      () async {
        final Uri firstUri = Uri.parse(
          'https://example.com/api/view/v4/stream/1',
        );
        final Uri secondUri = Uri.parse(
          'https://example.com/api/view/v4/stream/2',
        );
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: firstUri),
            SessionEndpoints(ndgrViewApiUri: secondUri),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient(
          connectResults: <bool>[true, false, true],
        );
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.canRetryFromTerminal, isFalse);

        final bool reconnected = await supervisor.onNdgrStreamStalled();
        expect(reconnected, isTrue);
        expect(supervisor.reconnectCount, 2);

        supervisor.recordReceivedAt(timestamp: DateTime(2026, 1, 1));
        final bool failed = supervisor.fail(
          ConnectionErrorCode.ndgrStreamFailed,
        );
        expect(failed, isTrue);
        expect(supervisor.canRetryFromTerminal, isTrue);

        final bool retried = supervisor.retryConnectionFromTerminal();
        await _drainEventLoop();
        expect(retried, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        expect(supervisor.reconnectCount, 0);
        expect(supervisor.lastError, isNull);
        expect(supervisor.lastReceivedAt, isNull);
        expect(ndgrClient.connectedUris.last, secondUri);
      },
    );

    test(
      'retryConnectionFromTerminal is rejected outside terminal states',
      () async {
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[
              SessionEndpoints(
                ndgrViewApiUri: Uri.parse(
                  'https://example.com/api/view/v4/stream',
                ),
              ),
            ],
          ),
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);

        final bool retried = supervisor.retryConnectionFromTerminal();
        expect(retried, isFalse);
        expect(supervisor.status, ConnectionStatus.idle);
      },
    );

    test('canReconnectAutomatically is true only for a failure that may be '
        'temporary (#1039)', () {
      for (final (void Function(ConnectionSupervisor) close, bool expected)
          in <(void Function(ConnectionSupervisor), bool)>[
            ((s) => s.fail(ConnectionErrorCode.sessionWsConnectFailed), true),
            ((s) => s.fail(ConnectionErrorCode.ndgrStreamFailed), true),
            ((s) => s.fail(ConnectionErrorCode.loginRequired), false),
            ((s) => s.fail(ConnectionErrorCode.programNotFound), false),
            ((s) => s.fail(ConnectionErrorCode.unknownDisconnectReason), false),
            ((s) => s.stopByUser(), false),
            ((s) => s.endBroadcast(), false),
            (
              (s) =>
                  s.onStreamDisconnected(ConnectionErrorCode.ndgrStreamFailed),
              false,
            ),
          ]) {
        final ConnectionSupervisor supervisor = ConnectionSupervisor();
        addTearDown(supervisor.dispose);
        expect(supervisor.canReconnectAutomatically, isFalse);
        supervisor.startConnection();
        close(supervisor);
        expect(
          supervisor.canReconnectAutomatically,
          expected,
          reason: '${supervisor.status.code} ${supervisor.lastError?.code}',
        );
      }
    });

    test('recordReceivedAt notifies listeners by default', () {
      final ConnectionSupervisor supervisor = ConnectionSupervisor();
      addTearDown(supervisor.dispose);

      int notifyCount = 0;
      supervisor.addListener(() => notifyCount++);

      supervisor.recordReceivedAt(timestamp: DateTime(2026, 5, 1, 10, 0, 0));

      expect(supervisor.lastReceivedAt, DateTime(2026, 5, 1, 10, 0, 0));
      expect(notifyCount, 1);
    });

    test('logs one line per status change, without the error detail '
        '(#334)', () async {
      final FakeNdgrClient ndgrClient = FakeNdgrClient(
        connectResults: <bool>[true, false, true],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              ndgrViewApiUri: Uri.parse('https://example.com/view?key=secret'),
            ),
          ],
          connectExceptions: <Object>[
            SessionWsConnectException(
              SessionWsConnectFailureKind.connectFailed,
              cause: StateError('secret'),
            ),
          ],
        ),
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final List<String> logs = <String>[];
      await withCapturedDebugPrint(logs, () async {
        await _startAndDrain(supervisor);
        // Neither a message nor a failed attempt that keeps the status adds a
        // line.
        ndgrClient
          ..emitLiveMessage()
          ..emitLiveMessage();
        await _drainEventLoop();
        await supervisor.onNdgrStreamStalled();
        supervisor.stopByUser();
        // Rejected, so the status does not change.
        supervisor.onSessionWsConnected();
        await _drainEventLoop();
      });

      const String prefix = '[ConnectionSupervisor] status: ';
      expect(logs, <String>[
        '${prefix}IDLE -> CONNECTING_SESSION_WS '
            '(reconnects=0, firstConnectRetries=0)',
        '${prefix}CONNECTING_SESSION_WS -> RECONNECTING '
            '(reconnects=0, firstConnectRetries=1, '
            'error=SESSION_WS_CONNECT_FAILED)',
        '${prefix}RECONNECTING -> CONNECTING_SESSION_WS '
            '(reconnects=0, firstConnectRetries=1)',
        '${prefix}CONNECTING_SESSION_WS -> RESOLVING_ENDPOINTS '
            '(reconnects=0, firstConnectRetries=1)',
        '${prefix}RESOLVING_ENDPOINTS -> STREAMING_NDGR '
            '(reconnects=0, firstConnectRetries=0)',
        '${prefix}STREAMING_NDGR -> RECONNECTING '
            '(reconnects=0, firstConnectRetries=0, error=NDGR_STREAM_FAILED)',
        '${prefix}RECONNECTING -> STREAMING_NDGR '
            '(reconnects=2, firstConnectRetries=0)',
        '${prefix}STREAMING_NDGR -> STOPPED '
            '(reconnects=2, firstConnectRetries=0, error=USER_STOPPED)',
      ]);
    });

    test(
      'recordReceivedAt with notify:false updates timestamp without notifying',
      () {
        // Hot-loop callers (per-message ingestion) rely on this so that the
        // already-pending TimelineStore / StatisticsStore notify can flush
        // the new timestamp without re-running supervisor listeners
        // (wakelock / autosave plumbing) per comment.
        final ConnectionSupervisor supervisor = ConnectionSupervisor();
        addTearDown(supervisor.dispose);

        int notifyCount = 0;
        supervisor.addListener(() => notifyCount++);

        supervisor.recordReceivedAt(
          timestamp: DateTime(2026, 5, 1, 10, 0, 0),
          notify: false,
        );

        expect(supervisor.lastReceivedAt, DateTime(2026, 5, 1, 10, 0, 0));
        expect(notifyCount, 0);
      },
    );

    test('does not reconnect when stopped by user', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
          ),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      final bool stopped = supervisor.stopByUser();
      expect(stopped, isTrue);
      expect(supervisor.status, ConnectionStatus.stopped);

      final bool reconnectTriggered = await supervisor.onNdgrStreamStalled();
      expect(reconnectTriggered, isFalse);
      expect(supervisor.reconnectCount, 0);
      expect(ndgrClient.connectCalls, 1);
    });

    test('startConnection restarts from STOPPED via IDLE path', () async {
      final Uri firstUri = Uri.parse(
        'https://example.com/api/view/v4/stream/1',
      );
      final Uri secondUri = Uri.parse(
        'https://example.com/api/view/v4/stream/2',
      );
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: firstUri),
          SessionEndpoints(ndgrViewApiUri: secondUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      final bool firstStart = await _startAndDrain(supervisor);
      expect(firstStart, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      final bool stopped = supervisor.stopByUser();
      expect(stopped, isTrue);
      expect(supervisor.status, ConnectionStatus.stopped);

      final bool secondStart = await _startAndDrain(supervisor);
      expect(secondStart, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(ndgrClient.connectedUris.last, secondUri);
    });

    test(
      'maps session endpoint resolve timeout to SESSION_WS_TIMEOUT',
      () async {
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[],
            connectExceptions: <Object>[
              const SessionWsConnectException(
                SessionWsConnectFailureKind.endpointResolveTimeout,
              ),
            ],
          ),
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.reconnecting);
        expect(supervisor.lastError, ConnectionErrorCode.sessionWsTimeout);
      },
    );

    test(
      'maps session endpoint parse failure to ENDPOINT_RESOLVE_FAILED',
      () async {
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[],
            connectExceptions: <Object>[
              const SessionWsConnectException(
                SessionWsConnectFailureKind.endpointParseFailed,
              ),
            ],
          ),
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.reconnecting);
        expect(supervisor.lastError, ConnectionErrorCode.endpointResolveFailed);
      },
    );

    test(
      'treats session broadcastEnded as ENDED during endpoint resolution',
      () async {
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[],
            connectExceptions: <Object>[
              const SessionWsConnectException(
                SessionWsConnectFailureKind.broadcastEnded,
                cause: 'END_PROGRAM',
              ),
            ],
          ),
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.lastError, ConnectionErrorCode.broadcastEnded);
        expect(supervisor.lastErrorDetail, contains('END_PROGRAM'));
      },
    );

    test('preserves connectFailed cause for diagnostics', () async {
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[],
          connectExceptions: <Object>[
            SessionWsConnectException(
              SessionWsConnectFailureKind.connectFailed,
              cause: StateError('HandshakeException: 401 Unauthorized'),
            ),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.reconnecting);
      expect(supervisor.lastError, ConnectionErrorCode.sessionWsConnectFailed);
      expect(supervisor.lastErrorDetail, contains('HandshakeException'));
    });

    test('redacts URL query tokens from connectFailed cause', () async {
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[],
          connectExceptions: <Object>[
            SessionWsConnectException(
              SessionWsConnectFailureKind.connectFailed,
              cause: StateError(
                "Connection to 'https://a.live2.nicovideo.jp/wsapi/v2/watch/"
                "lv1?audience_token=SECRET_TOKEN_123#' was not upgraded",
              ),
            ),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.reconnecting);
      expect(
        supervisor.lastErrorDetail,
        contains('https://a.live2.nicovideo.jp/wsapi/v2/watch/lv1'),
      );
      expect(supervisor.lastErrorDetail, isNot(contains('SECRET_TOKEN_123')));
      expect(supervisor.lastErrorDetail, isNot(contains('audience_token')));
    });

    test('strips query, fragment and user info from the error detail', () {
      final ConnectionSupervisor supervisor = ConnectionSupervisor();
      addTearDown(supervisor.dispose);

      expect(supervisor.startConnection(), isTrue);
      expect(
        supervisor.fail(
          ConnectionErrorCode.ndgrStreamFailed,
          errorDetail:
              'failed: wss://user:pass@example.com/ws/dummy'
              '?key=dummy-value#frag (closed)',
        ),
        isTrue,
      );

      expect(
        supervisor.lastErrorDetail,
        'failed: wss://example.com/ws/dummy (closed)',
      );
    });

    test(
      'reconnects NDGR stall with same URI after disconnecting old stream',
      () async {
        final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: ndgrUri),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);

        final bool reconnected = await supervisor.onNdgrStreamStalled();
        expect(reconnected, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        expect(supervisor.reconnectCount, 1);
        expect(ndgrClient.disconnectCalls, 1);
        expect(ndgrClient.connectCalls, 2);
        expect(ndgrClient.connectedUris, <Uri>[ndgrUri, ndgrUri]);
      },
    );

    test('does not reconnect when broadcast ended', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(legacyWsUrl: Uri.parse('wss://example.com/legacy')),
        ],
      );
      final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: legacyClient,
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingLegacy);

      final bool ended = supervisor.endBroadcast();
      expect(ended, isTrue);
      expect(supervisor.status, ConnectionStatus.ended);

      final bool reconnectTriggered = await supervisor.onLegacyWsDisconnected();
      expect(reconnectTriggered, isFalse);
      expect(supervisor.reconnectCount, 0);
      expect(legacyClient.connectCalls, 1);
    });

    test(
      'reconnects legacy WS with same URL after disconnecting old stream',
      () async {
        final Uri legacyUrl = Uri.parse('wss://example.com/legacy');
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(legacyWsUrl: legacyUrl),
          ],
        );
        final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: legacyClient,
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingLegacy);

        final bool reconnected = await supervisor.onLegacyWsDisconnected();
        expect(reconnected, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingLegacy);
        expect(supervisor.reconnectCount, 1);
        expect(legacyClient.disconnectCalls, 1);
        expect(legacyClient.connectCalls, 2);
        expect(legacyClient.connectedUris, <Uri>[legacyUrl, legacyUrl]);
      },
    );

    test(
      'reconnects session WS path after disconnecting active clients',
      () async {
        final Uri firstNdgrUri = Uri.parse(
          'https://example.com/api/view/v4/stream/1',
        );
        final Uri secondNdgrUri = Uri.parse(
          'https://example.com/api/view/v4/stream/2',
        );
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: firstNdgrUri),
            SessionEndpoints(ndgrViewApiUri: secondNdgrUri),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: legacyClient,
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        expect(ndgrClient.connectedUris.last, firstNdgrUri);

        final bool reconnected = await supervisor.onSessionWsDisconnected();
        expect(reconnected, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        expect(supervisor.reconnectCount, 1);
        expect(sessionWsClient.connectCalls, 2);
        expect(sessionWsClient.disconnectCalls, 1);
        expect(ndgrClient.disconnectCalls, 1);
        expect(legacyClient.disconnectCalls, 1);
        expect(ndgrClient.connectedUris.last, secondNdgrUri);
      },
    );

    test('auto reconnects when session disconnect event is emitted', () async {
      final Uri firstNdgrUri = Uri.parse(
        'https://example.com/api/view/v4/stream/1',
      );
      final Uri secondNdgrUri = Uri.parse(
        'https://example.com/api/view/v4/stream/2',
      );
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: firstNdgrUri),
          SessionEndpoints(ndgrViewApiUri: secondNdgrUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      sessionWsClient.emitDisconnected();
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(supervisor.reconnectCount, 1);
      expect(sessionWsClient.connectCalls, 2);
      expect(ndgrClient.connectedUris.last, secondNdgrUri);
    });

    test('reconnects through the session WebSocket when the shared connection '
        'stops pinging (Issue #1036)', () {
      fakeAsync((FakeAsync async) {
        final session_impl.SessionWsClient client =
            session_impl.SessionWsClient(
              lv: 'lv123456789',
              channelFactory: (_, _) => FakeSessionWsChannel(),
              endpointResolveTimeout: const Duration(days: 1),
            );
        final Uri firstUri = Uri.parse(
          'https://example.com/api/view/v4/stream/1',
        );
        final Uri secondUri = Uri.parse(
          'https://example.com/api/view/v4/stream/2',
        );
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: firstUri),
            SessionEndpoints(ndgrViewApiUri: secondUri),
          ],
        );
        // The adapter in `main.dart`, which is private, passes it on like this.
        client.events
            .where(
              (session_impl.SessionWsEvent event) =>
                  event.type == session_impl.SessionWsEventType.disconnected,
            )
            .listen((_) => sessionWsClient.emitDisconnected());
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        unawaited(client.connect());
        supervisor.startConnection();
        async.flushMicrotasks();
        expect(ndgrClient.connectedUris, <Uri>[firstUri]);

        async.elapse(session_impl.SessionWsClient.defaultPingTimeout);

        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        expect(sessionWsClient.connectCalls, 2);
        expect(ndgrClient.connectedUris, <Uri>[firstUri, secondUri]);

        supervisor.dispose();
        unawaited(client.dispose());
        async.flushMicrotasks();
      });
    });

    test('reconnects the session WebSocket after the comment stream when both '
        'drop (Issue #1036)', () async {
      final Uri firstUri = Uri.parse(
        'https://example.com/api/view/v4/stream/1',
      );
      final Uri secondUri = Uri.parse(
        'https://example.com/api/view/v4/stream/2',
      );
      final Completer<void> backoff = Completer<void>();
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: firstUri),
          SessionEndpoints(ndgrViewApiUri: secondUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) => backoff.future,
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      await _startAndDrain(supervisor);

      // A dead network stalls the comment stream first. The session WebSocket
      // is found dead while that reconnect is still waiting.
      ndgrClient.emitStalled();
      await _drainEventLoop();
      sessionWsClient.emitDisconnected();
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.reconnecting);
      expect(sessionWsClient.connectCalls, 1);
      final CommentPostResult refused = await supervisor.postComment(
        text: 'a',
        vpos: 0,
        isAnonymous: false,
      );
      expect(refused.errorCode, CommentPostErrorCode.networkError);
      expect(sessionWsClient.postCalls, 0);

      backoff.complete();
      await _drainEventLoop();
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(sessionWsClient.connectCalls, 2);
      expect(ndgrClient.connectedUris, <Uri>[firstUri, firstUri, secondUri]);
    });

    test('refuses a post while the session WebSocket is being connected, and '
        'allows it again afterwards (Issue #1036)', () async {
      final Uri uri = Uri.parse('https://example.com/api/view/v4/stream/1');
      final Completer<SessionEndpoints> firstConnect =
          Completer<SessionEndpoints>();
      final Completer<SessionEndpoints> reconnect =
          Completer<SessionEndpoints>();
      final Completer<void> backoff = Completer<void>();
      final FakeSessionWsClient sessionWsClient =
          FakeSessionWsClient(endpointsQueue: <SessionEndpoints>[])
            ..resolveOverride = (int call) =>
                call == 1 ? firstConnect.future : reconnect.future;
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) => backoff.future,
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      Future<bool> canPost() async {
        final int before = sessionWsClient.postCalls;
        final CommentPostResult result = await supervisor.postComment(
          text: 'a',
          vpos: 0,
          isAnonymous: false,
        );
        if (!result.success) {
          expect(result.errorCode, CommentPostErrorCode.networkError);
          expect(sessionWsClient.postCalls, before);
        }
        return result.success;
      }

      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.connectingSessionWs);
      expect(await canPost(), isFalse);

      firstConnect.complete(SessionEndpoints(ndgrViewApiUri: uri));
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(await canPost(), isTrue);

      sessionWsClient.emitDisconnected();
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.reconnecting);
      expect(await canPost(), isFalse);

      backoff.complete();
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.connectingSessionWs);
      expect(await canPost(), isFalse);

      reconnect.complete(SessionEndpoints(ndgrViewApiUri: uri));
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(await canPost(), isTrue);
    });

    test('still posts while only the comment stream reconnects '
        '(Issue #1036)', () async {
      final Completer<void> backoff = Completer<void>();
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse(
              'https://example.com/api/view/v4/stream/1',
            ),
          ),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) => backoff.future,
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      await _startAndDrain(supervisor);

      ndgrClient.emitDisconnected();
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.reconnecting);
      final CommentPostResult result = await supervisor.postComment(
        text: 'a',
        vpos: 0,
        isAnonymous: false,
      );

      expect(result.success, isTrue);
      expect(sessionWsClient.postCalls, 1);
      backoff.complete();
      await _drainEventLoop();
    });

    test(
      'stops reconnect loop immediately when session reconnect ends broadcast',
      () async {
        final Uri firstNdgrUri = Uri.parse(
          'https://example.com/api/view/v4/stream/1',
        );
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: firstNdgrUri),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);

        sessionWsClient.queueConnectException(
          const SessionWsConnectException(
            SessionWsConnectFailureKind.broadcastEnded,
            cause: 'END_PROGRAM',
          ),
        );
        final bool reconnected = await supervisor.onSessionWsDisconnected();
        expect(reconnected, isFalse);
        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.lastError, ConnectionErrorCode.broadcastEnded);
        expect(supervisor.lastErrorDetail, contains('END_PROGRAM'));
        expect(supervisor.reconnectCount, 1);
      },
    );

    test(
      'legacy reconnect falls back to session after 3 consecutive failures',
      () async {
        final Uri originalLegacyUrl = Uri.parse('wss://example.com/legacy/1');
        final Uri refreshedLegacyUrl = Uri.parse('wss://example.com/legacy/2');

        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(legacyWsUrl: originalLegacyUrl),
            SessionEndpoints(legacyWsUrl: refreshedLegacyUrl),
          ],
        );
        final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient(
          connectResults: <bool>[true, false, false, false, true],
        );

        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: legacyClient,
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingLegacy);

        final bool reconnected = await supervisor.onLegacyWsDisconnected();
        expect(reconnected, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingLegacy);
        expect(supervisor.reconnectCount, 4);
        expect(sessionWsClient.connectCalls, 2);
        expect(sessionWsClient.disconnectCalls, 1);
        expect(legacyClient.disconnectCalls, 4);
        expect(legacyClient.connectedUris.last, refreshedLegacyUrl);
      },
    );

    group('NDGR URL lookup after repeated failures (#1038)', () {
      final Uri url = Uri.parse('https://example.com/api/view/v4/1');
      final Uri newUrl = Uri.parse('https://example.com/api/view/v4/2');
      const NdgrResumeCursor cursor = NdgrResumeCursor(at: '100', next: '100');

      ConnectionSupervisor build(
        FakeSessionWsClient session,
        FakeNdgrClient ndgr, {
        FakeLegacyCommentClient? legacy,
        int threshold = 3,
        List<int>? delaySeconds,
      }) {
        Future<void> delay(Duration duration) async {
          delaySeconds?.add(duration.inSeconds);
        }

        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: session,
          ndgrClient: ndgr,
          legacyCommentClient: legacy ?? FakeLegacyCommentClient(),
          ndgrSameUrlFailureThreshold: threshold,
          delayExecutor: delay,
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);
        return supervisor;
      }

      for (final (String name, Uri lookedUp, NdgrResumeCursor? resumeFrom)
          in <(String, Uri, NdgrResumeCursor?)>[
            ('a new URL without the old position', newUrl, null),
            ('the same URL from the last position', url, cursor),
          ]) {
        test(
          '3 failed connects look the URL up, and connect to $name',
          () async {
            final FakeSessionWsClient session = FakeSessionWsClient(
              endpointsQueue: <SessionEndpoints>[
                SessionEndpoints(ndgrViewApiUri: url),
                SessionEndpoints(ndgrViewApiUri: lookedUp),
              ],
            );
            final FakeNdgrClient ndgr = FakeNdgrClient(
              connectResults: <bool>[true, false, false, false, true],
            );
            final List<int> delaySeconds = <int>[];
            final ConnectionSupervisor supervisor = build(
              session,
              ndgr,
              delaySeconds: delaySeconds,
            );
            await _startAndDrain(supervisor);

            expect(
              await supervisor.onNdgrStreamStalled(resumeCursor: cursor),
              isTrue,
            );

            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            expect(session.connectCalls, 2);
            expect(ndgr.connectedUris, <Uri>[url, url, url, url, lookedUp]);
            expect(ndgr.connectedResumeCursors, <NdgrResumeCursor?>[
              null,
              cursor,
              cursor,
              cursor,
              resumeFrom,
            ]);
            // The lookup is one more attempt, not a fresh start.
            expect(supervisor.reconnectCount, 4);
            expect(delaySeconds, <int>[1, 2, 4, 6]);
          },
        );
      }

      test('the threshold can be changed', () async {
        final FakeSessionWsClient session = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: url),
            SessionEndpoints(ndgrViewApiUri: newUrl),
          ],
        );
        final FakeNdgrClient ndgr = FakeNdgrClient(
          connectResults: <bool>[true, false, true],
        );
        final ConnectionSupervisor supervisor = build(
          session,
          ndgr,
          threshold: 1,
        );
        await _startAndDrain(supervisor);

        expect(await supervisor.onNdgrStreamStalled(), isTrue);

        expect(ndgr.connectedUris, <Uri>[url, url, newUrl]);
      });

      test('streams that drop before they are stable count as failures, and '
          'lookups do not extend the 9 attempts', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

          final List<int> attemptsWithLookup = <int>[];
          for (int attempt = 1; attempt <= 9; attempt += 1) {
            final int before = h.session.connectCalls;
            h.dropAndReconnect(h.ndgr.emitDisconnected);
            if (h.session.connectCalls > before) {
              attemptsWithLookup.add(attempt);
            }
          }
          expect(attemptsWithLookup, <int>[4, 7]);
          expect(h.delaySeconds, <int>[1, 2, 4, 6, 8, 10, 15, 20, 30]);

          h.ndgr.emitDisconnected();
          async.elapse(const Duration(minutes: 5));
          expect(h.supervisor.status, ConnectionStatus.failed);
          expect(h.delaySeconds, hasLength(9));
          h.disposeAndExpectNoTimers();
        });
      });

      test('a stable stream clears the failures', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

          for (int round = 0; round < 3; round += 1) {
            for (int i = 0; i < 3; i += 1) {
              h.dropAndReconnect(h.ndgr.emitDisconnected);
            }
            async.elapse(ConnectionSupervisor.quietStreamStableDuration);
          }

          expect(h.session.connectCalls, 1);
          h.disposeAndExpectNoTimers();
        });
      });

      test('a lookup that never answers counts as failed after the attempt '
          'limit, and its late result is dropped', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);
          for (int i = 0; i < 3; i += 1) {
            h.dropAndReconnect(h.ndgr.emitDisconnected);
          }
          final Completer<SessionEndpoints> hanging =
              Completer<SessionEndpoints>();
          h.session.resolveOverride = (int call) => call == 2
              ? hanging.future
              : Future<SessionEndpoints>.value(
                  SessionEndpoints(ndgrViewApiUri: newUrl),
                );

          h.ndgr.emitDisconnected();
          async.elapse(
            const Duration(seconds: 6 - 1) +
                ConnectionAttemptTimeBudget.overall,
          );
          expect(h.supervisor.status, ConnectionStatus.connectingSessionWs);
          final int disconnects = h.session.disconnectCalls;
          async.elapse(const Duration(seconds: 1));
          expect(h.session.disconnectCalls, disconnects + 1);
          expect(h.supervisor.status, ConnectionStatus.reconnecting);
          expect(h.supervisor.lastError, ConnectionErrorCode.ndgrStreamFailed);
          hanging.complete(SessionEndpoints(ndgrViewApiUri: url));
          async.elapse(const Duration(seconds: 8));

          expect(h.supervisor.status, ConnectionStatus.streamingNdgr);
          expect(h.supervisor.reconnectCount, 5);
          expect(h.ndgr.connectedUris, isNot(contains(url)));
          expect(h.ndgr.connectedUris.last, newUrl);
          h.disposeAndExpectNoTimers();
        });
      });

      test('a lookup that never answers leaves the next program alone', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);
          for (int i = 0; i < 3; i += 1) {
            h.dropAndReconnect(h.ndgr.emitDisconnected);
          }
          h.session.resolveOverride = (int call) => call == 2
              ? Completer<SessionEndpoints>().future
              : Future<SessionEndpoints>.value(_ndgrEndpoints);
          h.ndgr.emitDisconnected();
          async.elapse(const Duration(seconds: 10));
          expect(h.supervisor.status, ConnectionStatus.connectingSessionWs);

          h.supervisor.stopByUser();
          h.supervisor.startConnection();
          async.flushMicrotasks();
          final int disconnects = h.session.disconnectCalls;
          async.elapse(const Duration(minutes: 2));

          expect(h.supervisor.status, ConnectionStatus.streamingNdgr);
          expect(h.session.disconnectCalls, disconnects);
          expect(h.supervisor.lastError, isNull);
          h.disposeAndExpectNoTimers();
        });
      });

      test('a failed lookup is repeated on the next attempt', () async {
        final FakeSessionWsClient session = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: url),
            SessionEndpoints(ndgrViewApiUri: newUrl),
          ],
        );
        final FakeNdgrClient ndgr = FakeNdgrClient(
          connectResults: <bool>[true, false, false, false, true],
        );
        final ConnectionSupervisor supervisor = build(session, ndgr);
        await _startAndDrain(supervisor);
        session.queueConnectException(
          const SessionWsConnectException(
            SessionWsConnectFailureKind.connectFailed,
          ),
        );

        expect(await supervisor.onNdgrStreamStalled(), isTrue);

        expect(session.connectCalls, 3);
        expect(ndgr.connectedUris, <Uri>[url, url, url, url, newUrl]);
        expect(supervisor.reconnectCount, 5);
      });

      test(
        'a lookup that switches to a legacy URL that fails is repeated',
        () async {
          final FakeSessionWsClient session = FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[
              SessionEndpoints(ndgrViewApiUri: url),
              _legacyEndpoints,
              SessionEndpoints(ndgrViewApiUri: newUrl),
            ],
          );
          final FakeNdgrClient ndgr = FakeNdgrClient(
            connectResults: <bool>[true, false, false, false, true],
          );
          final ConnectionSupervisor supervisor = build(
            session,
            ndgr,
            legacy: FakeLegacyCommentClient(connectResults: <bool>[false]),
          );
          await _startAndDrain(supervisor);

          expect(await supervisor.onNdgrStreamStalled(), isTrue);

          expect(supervisor.status, ConnectionStatus.streamingNdgr);
          expect(ndgr.connectedUris.last, newUrl);
        },
      );

      test(
        'a lookup that finds the broadcast over ends the connection',
        () async {
          final FakeSessionWsClient session = FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[
              SessionEndpoints(ndgrViewApiUri: url),
            ],
          );
          final FakeNdgrClient ndgr = FakeNdgrClient(
            connectResults: <bool>[true, false, false, false],
          );
          final ConnectionSupervisor supervisor = build(session, ndgr);
          await _startAndDrain(supervisor);
          session.queueConnectException(
            const SessionWsConnectException(
              SessionWsConnectFailureKind.broadcastEnded,
            ),
          );

          expect(await supervisor.onNdgrStreamStalled(), isFalse);

          expect(supervisor.status, ConnectionStatus.ended);
          expect(supervisor.hasStreamedSinceConnectionStart, isTrue);
          expect(session.connectCalls, 2);
          expect(ndgr.connectCalls, 4);
        },
      );

      for (final bool startsNextProgram in <bool>[false, true]) {
        test('a lookup that finishes after the user stopped'
            '${startsNextProgram ? ' and opened another program' : ''} '
            'connects to nothing', () async {
          final Uri nextProgramUrl = Uri.parse(
            'https://example.com/api/view/v4/next-program',
          );
          final Completer<SessionEndpoints> lookup =
              Completer<SessionEndpoints>();
          final FakeSessionWsClient session =
              FakeSessionWsClient(endpointsQueue: <SessionEndpoints>[])
                ..resolveOverride = (int call) => switch (call) {
                  1 => Future<SessionEndpoints>.value(
                    SessionEndpoints(ndgrViewApiUri: url),
                  ),
                  2 => lookup.future,
                  _ => Future<SessionEndpoints>.value(
                    SessionEndpoints(ndgrViewApiUri: nextProgramUrl),
                  ),
                };
          final FakeNdgrClient ndgr = FakeNdgrClient(
            connectResults: <bool>[true, false, false, false],
          );
          final ConnectionSupervisor supervisor = build(session, ndgr);
          await _startAndDrain(supervisor);
          final Future<bool> reconnect = supervisor.onNdgrStreamStalled();
          await _drainEventLoop();
          expect(session.connectCalls, 2);

          expect(supervisor.stopByUser(), isTrue);
          if (startsNextProgram) {
            await _startAndDrain(supervisor);
          }
          lookup.complete(SessionEndpoints(ndgrViewApiUri: newUrl));

          expect(await reconnect, isFalse);
          await _drainEventLoop();
          expect(ndgr.connectedUris, isNot(contains(newUrl)));
          expect(
            supervisor.status,
            startsNextProgram
                ? ConnectionStatus.streamingNdgr
                : ConnectionStatus.stopped,
          );
          expect(supervisor.reconnectCount, startsNextProgram ? 0 : 4);
        });
      }
    });

    test('counts connect failures of the real legacy client, falls back to '
        'session and finally fails (Issue #1032)', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          for (int i = 1; i <= 3; i += 1)
            SessionEndpoints(
              legacyWsUrl: Uri.parse('wss://example.com/legacy/$i'),
            ),
        ],
      );
      final FakeLegacyWebSocket firstSocket = FakeLegacyWebSocket();
      final List<String> attemptedPaths = <String>[];
      final _RealLegacyCommentClient legacyClient = _RealLegacyCommentClient((
        String url,
      ) async {
        attemptedPaths.add(Uri.parse(url).pathSegments.last);
        if (attemptedPaths.length == 1) {
          return firstSocket;
        }
        throw StateError('connection refused');
      });
      addTearDown(legacyClient.dispose);
      final List<Duration> delays = <Duration>[];
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: legacyClient,
        delayExecutor: (Duration delay) async {
          delays.add(delay);
          // Yield, so that endless retries would hit the timeout below.
          await Future<void>.delayed(Duration.zero);
        },
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      final Completer<void> failed = Completer<void>();
      supervisor.addListener(() {
        if (supervisor.status == ConnectionStatus.failed &&
            !failed.isCompleted) {
          failed.complete();
        }
      });

      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.streamingLegacy);

      await firstSocket.finish();
      await failed.future.timeout(const Duration(seconds: 5));
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.failed);
      expect(supervisor.lastError, ConnectionErrorCode.legacyWsFailed);
      expect(delays, <Duration>[
        for (int i = 1; i <= 9; i += 1) supervisor.backoffDelayForAttempt(i),
      ]);
      // URL 1 connects once and fails three times; then the session gives URL 2.
      expect(attemptedPaths.join(), '1111222233');
      expect(sessionWsClient.connectCalls, 3);
    });

    test('auto reconnects when legacy disconnect event is emitted', () async {
      final Uri legacyUrl = Uri.parse('wss://example.com/legacy');
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(legacyWsUrl: legacyUrl),
        ],
      );
      final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: legacyClient,
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingLegacy);

      legacyClient.emitDisconnected();
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.streamingLegacy);
      expect(supervisor.reconnectCount, 1);
      expect(legacyClient.disconnectCalls, 1);
      expect(legacyClient.connectCalls, 2);
      expect(legacyClient.connectedUris, <Uri>[legacyUrl, legacyUrl]);
    });

    test('reconnect loop stops when user stops during backoff delay', () async {
      final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
      final Completer<void> delayCompleter = Completer<void>();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: ndgrUri),
          ],
        ),
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) => delayCompleter.future,
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);

      final Future<bool> reconnectFuture = supervisor.onNdgrStreamStalled();
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.reconnecting);

      final bool stopped = supervisor.stopByUser();
      expect(stopped, isTrue);
      expect(supervisor.status, ConnectionStatus.stopped);

      delayCompleter.complete();
      final bool reconnectResult = await reconnectFuture;
      expect(reconnectResult, isFalse);
      expect(supervisor.status, ConnectionStatus.stopped);
    });

    test(
      'reconnect loop stops when broadcast ends during backoff delay',
      () async {
        final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
        final Completer<void> delayCompleter = Completer<void>();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[
              SessionEndpoints(ndgrViewApiUri: ndgrUri),
            ],
          ),
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) => delayCompleter.future,
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);

        final Future<bool> reconnectFuture = supervisor.onNdgrStreamStalled();
        await _drainEventLoop();
        expect(supervisor.status, ConnectionStatus.reconnecting);

        final bool ended = supervisor.endBroadcast();
        expect(ended, isTrue);
        expect(supervisor.status, ConnectionStatus.ended);

        delayCompleter.complete();
        final bool reconnectResult = await reconnectFuture;
        expect(reconnectResult, isFalse);
        expect(supervisor.status, ConnectionStatus.ended);
      },
    );

    test('moves to failed when max reconnect attempts are exceeded', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
          ),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient(
        connectResults: <bool>[true, false, false],
      );

      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        maxReconnectAttempts: 2,
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      final bool reconnected = await supervisor.onNdgrStreamStalled();
      expect(reconnected, isFalse);
      expect(supervisor.status, ConnectionStatus.failed);
      expect(supervisor.reconnectCount, 2);
      expect(supervisor.lastError, ConnectionErrorCode.ndgrStreamFailed);
    });

    test('uses 9 as default max reconnect attempts', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
          ),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient(
        connectResults: <bool>[
          true,
          false,
          false,
          false,
          false,
          false,
          false,
          false,
          false,
          false,
        ],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      expect(await _startAndDrain(supervisor), isTrue);
      expect(await supervisor.onNdgrStreamStalled(), isFalse);
      expect(supervisor.status, ConnectionStatus.failed);
      expect(supervisor.reconnectCount, 9);
      expect(supervisor.lastError, ConnectionErrorCode.ndgrStreamFailed);
    });

    test('auto reconnects when NDGR stall event is emitted', () async {
      final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: ndgrUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      const NdgrResumeCursor cursor = NdgrResumeCursor(
        at: 'now',
        next: 'segment-1',
      );
      ndgrClient.emitStalled(resumeCursor: cursor);
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(supervisor.reconnectCount, 1);
      expect(ndgrClient.disconnectCalls, 1);
      expect(ndgrClient.connectCalls, 2);
      expect(ndgrClient.connectedResumeCursors.last?.at, 'now');
      expect(ndgrClient.connectedResumeCursors.last?.next, 'segment-1');
    });

    // Issue #1030: a successful reconnect alone must not reset the count, or
    // a server that accepts and drops at once is retried every second forever.
    for (final (
          String name,
          SessionEndpoints endpoints,
          void Function(_StabilityHarness h) drop,
        )
        in <(String, SessionEndpoints, void Function(_StabilityHarness))>[
          (
            'NDGR stream',
            _ndgrEndpoints,
            (_StabilityHarness h) => h.ndgr.emitDisconnected(),
          ),
          (
            'legacy stream',
            _legacyEndpoints,
            (_StabilityHarness h) => h.legacy.emitDisconnected(),
          ),
          (
            'session WebSocket',
            _ndgrEndpoints,
            (_StabilityHarness h) => h.session.emitDisconnected(),
          ),
        ]) {
      test('backs off and fails when the $name drops right after every '
          'reconnect (#1030)', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, endpoints);

          for (int i = 0; i < 9; i += 1) {
            h.dropAndReconnect(() => drop(h));
            expect(h.supervisor.reconnectCount, i + 1);
          }
          expect(h.delaySeconds, <int>[1, 2, 4, 6, 8, 10, 15, 20, 30]);

          final int ndgrDisconnects = h.ndgr.disconnectCalls;
          final int legacyDisconnects = h.legacy.disconnectCalls;
          drop(h);
          async.elapse(const Duration(minutes: 5));

          expect(h.supervisor.status, ConnectionStatus.failed);
          expect(h.delaySeconds, hasLength(9));
          // A comment stream that did not drop must not keep delivering.
          expect(h.ndgr.disconnectCalls, ndgrDisconnects + 1);
          expect(h.legacy.disconnectCalls, legacyDisconnects + 1);
          h.disposeAndExpectNoTimers();
        });
      });
    }

    test('past comments alone do not reset the count (#1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

        for (int i = 0; i < 9; i += 1) {
          h.dropAndReconnect(h.ndgr.emitDisconnected);
          // The app records every received message, past comments included;
          // only live ones are also reported by the client.
          h.supervisor.recordReceivedAt(notify: false);
          async.elapse(const Duration(seconds: 10));
        }

        expect(h.delaySeconds, <int>[1, 2, 4, 6, 8, 10, 15, 20, 30]);
        h.ndgr.emitDisconnected();
        async.flushMicrotasks();
        expect(h.supervisor.status, ConnectionStatus.failed);
        h.disposeAndExpectNoTimers();
      });
    });

    test('a stream that connects but stalls without a message does not reset '
        'the count (#1030)', () {
      expect(
        ConnectionSupervisor.quietStreamStableDuration,
        greaterThan(NdgrStallDetector.defaultThreshold * 2),
      );
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

        for (int i = 0; i < 3; i += 1) {
          h.dropAndReconnect(h.ndgr.emitStalled);
          async.elapse(
            NdgrStallDetector.defaultThreshold + const Duration(seconds: 1),
          );
        }

        expect(h.delaySeconds, <int>[1, 2, 4]);
        h.disposeAndExpectNoTimers();
      });
    });

    for (final (
          String name,
          SessionEndpoints endpoints,
          void Function(_StabilityHarness h) drop,
          void Function(_StabilityHarness h) receive,
        )
        in <
          (
            String,
            SessionEndpoints,
            void Function(_StabilityHarness),
            void Function(_StabilityHarness),
          )
        >[
          (
            'NDGR',
            _ndgrEndpoints,
            (_StabilityHarness h) => h.ndgr.emitDisconnected(),
            (_StabilityHarness h) => h.ndgr.emitLiveMessage(),
          ),
          (
            'legacy',
            _legacyEndpoints,
            (_StabilityHarness h) => h.legacy.emitDisconnected(),
            (_StabilityHarness h) => h.legacy.emitLiveMessage(),
          ),
        ]) {
      test('resets the count once a $name stream lasts after a live message '
          '(#1030)', () {
        fakeAsync((FakeAsync async) {
          final _StabilityHarness h = _StabilityHarness(async, endpoints);
          h.dropAndReconnect(() => drop(h));
          h.dropAndReconnect(() => drop(h));
          expect(h.supervisor.reconnectCount, 2);
          int notifications = 0;
          h.supervisor.addListener(() => notifications += 1);

          // Later messages must not postpone the reset.
          for (int i = 0; i < 4; i += 1) {
            receive(h);
            async.elapse(const Duration(seconds: 1));
          }
          expect(h.supervisor.reconnectCount, 2);
          expect(notifications, 0);
          receive(h);
          async.elapse(const Duration(seconds: 1));
          expect(h.supervisor.reconnectCount, 0);
          expect(notifications, 1);

          h.dropAndReconnect(() => drop(h));
          expect(h.delaySeconds, <int>[1, 2, 1]);
          h.disposeAndExpectNoTimers();
        });
      });
    }

    test('drops right after a live message still back off (#1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

        // An active program: comments arrive on every reconnect, but the
        // session WebSocket does not last.
        for (int i = 0; i < 4; i += 1) {
          h.dropAndReconnect(h.session.emitDisconnected);
          h.ndgr.emitLiveMessage();
          async.elapse(const Duration(seconds: 1));
        }

        expect(h.delaySeconds, <int>[1, 2, 4, 6]);
        h.disposeAndExpectNoTimers();
      });
    });

    test('a healthy program without live messages never fails, however often '
        'it stalls (#237, #1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);

        for (int i = 0; i < 12; i += 1) {
          h.dropAndReconnect(h.ndgr.emitStalled);
          async.elapse(const Duration(seconds: 60));
          expect(h.supervisor.reconnectCount, 0);
        }

        expect(h.supervisor.status, ConnectionStatus.streamingNdgr);
        expect(h.delaySeconds, everyElement(1));
        expect(h.delaySeconds, hasLength(12));
        h.disposeAndExpectNoTimers();
      });
    });

    test('a late first live message does not postpone the reset (#1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);
        h.dropAndReconnect(h.ndgr.emitDisconnected);
        async.elapse(const Duration(seconds: 58));
        h.ndgr.emitLiveMessage();
        async.elapse(const Duration(seconds: 1));
        expect(h.supervisor.reconnectCount, 1);

        async.elapse(const Duration(seconds: 1));
        expect(h.supervisor.reconnectCount, 0);
        expect(async.nonPeriodicTimerCount, 0);
        h.disposeAndExpectNoTimers();
      });
    });

    test('neither a message nor the time of an earlier stream resets the '
        'count of the next one (#1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);
        h.dropAndReconnect(h.ndgr.emitDisconnected);
        async.elapse(const Duration(seconds: 56));
        h.ndgr.emitLiveMessage();
        async.elapse(const Duration(seconds: 3));

        // Both waits of the first stream would now end within seconds.
        h.ndgr.emitDisconnected();
        async.flushMicrotasks();
        expect(h.supervisor.status, ConnectionStatus.reconnecting);
        h.ndgr.emitLiveMessage();
        async.elapse(const Duration(seconds: 2));
        expect(h.supervisor.status, ConnectionStatus.streamingNdgr);
        async.elapse(const Duration(seconds: 50));
        expect(h.supervisor.reconnectCount, 2);

        async.elapse(const Duration(seconds: 10));
        expect(h.supervisor.reconnectCount, 0);
        h.disposeAndExpectNoTimers();
      });
    });

    test('stopping cancels the wait, and it does not carry over to the next '
        'program (#1030)', () {
      fakeAsync((FakeAsync async) {
        final _StabilityHarness h = _StabilityHarness(async, _ndgrEndpoints);
        h.dropAndReconnect(h.ndgr.emitDisconnected);
        h.ndgr.emitLiveMessage();
        async.flushMicrotasks();
        expect(async.nonPeriodicTimerCount, 2);

        expect(h.supervisor.stopByUser(), isTrue);
        expect(async.nonPeriodicTimerCount, 0);
        h.ndgr.emitLiveMessage();
        async.elapse(const Duration(minutes: 2));
        expect(h.supervisor.reconnectCount, 1);

        expect(h.supervisor.startConnection(), isTrue);
        async.flushMicrotasks();
        expect(h.supervisor.status, ConnectionStatus.streamingNdgr);
        expect(h.supervisor.reconnectCount, 0);
        h.dropAndReconnect(h.ndgr.emitDisconnected);
        expect(h.supervisor.reconnectCount, 1);
        h.disposeAndExpectNoTimers();
      });
    });

    test(
      'auto transitions to ENDED when NDGR broadcast ended event is emitted',
      () async {
        final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(ndgrViewApiUri: ndgrUri),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);

        ndgrClient.emitBroadcastEnded();
        await _drainEventLoop();

        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.lastError, ConnectionErrorCode.broadcastEnded);
      },
    );

    test('does not reconnect after NDGR broadcast ended event', () async {
      final Uri ndgrUri = Uri.parse('https://example.com/api/view/v4/stream');
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: ndgrUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      final bool started = await _startAndDrain(supervisor);
      expect(started, isTrue);

      ndgrClient.emitBroadcastEnded();
      await _drainEventLoop();

      expect(supervisor.status, ConnectionStatus.ended);

      // Subsequent NDGR disconnect should not trigger reconnect.
      ndgrClient.emitDisconnected();
      await _drainEventLoop();
      expect(supervisor.reconnectCount, 0);
      expect(supervisor.status, ConnectionStatus.ended);
    });

    test(
      'auto transitions to ENDED when session broadcast ended event is emitted',
      () async {
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              legacyWsUrl: Uri.parse('wss://example.com/legacy'),
            ),
          ],
        );
        final FakeLegacyCommentClient legacyClient = FakeLegacyCommentClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: legacyClient,
          delayExecutor: (_) async {},
          jitterProvider: (_) => Duration.zero,
        );
        addTearDown(supervisor.dispose);

        final bool started = await _startAndDrain(supervisor);
        expect(started, isTrue);
        expect(supervisor.status, ConnectionStatus.streamingLegacy);

        sessionWsClient.emitBroadcastEnded();
        await _drainEventLoop();

        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.lastError, ConnectionErrorCode.broadcastEnded);

        legacyClient.emitDisconnected();
        await _drainEventLoop();
        expect(supervisor.reconnectCount, 0);
      },
    );

    // Issue #1017: 「最初から終わった放送を開いた」と「ライブ視聴中に
    // 再接続の途中で終了を知った」を区別するためのフラグ。アプリ側は
    // endpoint 解決（programinfo）の最中にこの値を読むので、テストでも
    // connectAndResolveEndpoints が呼ばれた瞬間の値を記録して検証する。
    test(
      'hasStreamedSinceConnectionStart is false when opening an ended broadcast',
      () async {
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[],
          connectExceptions: <Object>[
            const SessionWsConnectException(
              SessionWsConnectFailureKind.broadcastEnded,
            ),
          ],
        );
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: FakeNdgrClient(),
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);
        final List<bool> seenDuringResolve = <bool>[];
        sessionWsClient.onConnectAndResolveEndpoints = () {
          seenDuringResolve.add(supervisor.hasStreamedSinceConnectionStart);
        };

        expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
        final bool started = await _startAndDrain(supervisor);

        expect(started, isTrue);
        expect(seenDuringResolve, <bool>[false]);
        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
      },
    );

    test('hasStreamedSinceConnectionStart stays true when session reconnect '
        'finds the broadcast ended', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
          ),
        ],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      final List<bool> seenDuringResolve = <bool>[];
      sessionWsClient.onConnectAndResolveEndpoints = () {
        seenDuringResolve.add(supervisor.hasStreamedSinceConnectionStart);
      };

      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(supervisor.hasStreamedSinceConnectionStart, isTrue);

      sessionWsClient.queueConnectException(
        const SessionWsConnectException(
          SessionWsConnectFailureKind.broadcastEnded,
        ),
      );
      final bool reconnected = await supervisor.onSessionWsDisconnected();

      expect(reconnected, isFalse);
      expect(seenDuringResolve, <bool>[false, true]);
      expect(supervisor.status, ConnectionStatus.ended);
      expect(supervisor.lastError, ConnectionErrorCode.broadcastEnded);
      expect(supervisor.hasStreamedSinceConnectionStart, isTrue);
    });

    test('hasStreamedSinceConnectionStart stays true when legacy fallback '
        'finds the broadcast ended', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(legacyWsUrl: Uri.parse('wss://example.com/l')),
        ],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(
          connectResults: <bool>[true, false, false, false],
        ),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);
      final List<bool> seenDuringResolve = <bool>[];
      sessionWsClient.onConnectAndResolveEndpoints = () {
        seenDuringResolve.add(supervisor.hasStreamedSinceConnectionStart);
      };

      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.streamingLegacy);

      sessionWsClient.queueConnectException(
        const SessionWsConnectException(
          SessionWsConnectFailureKind.broadcastEnded,
        ),
      );
      final bool reconnected = await supervisor.onLegacyWsDisconnected();

      expect(reconnected, isFalse);
      expect(seenDuringResolve, <bool>[false, true]);
      expect(supervisor.status, ConnectionStatus.ended);
      expect(supervisor.hasStreamedSinceConnectionStart, isTrue);
    });

    test(
      'hasStreamedSinceConnectionStart resets when a new connection starts',
      () async {
        final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[
            SessionEndpoints(
              ndgrViewApiUri: Uri.parse(
                'https://example.com/api/view/v4/stream',
              ),
            ),
          ],
        );
        final FakeNdgrClient ndgrClient = FakeNdgrClient();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: sessionWsClient,
          ndgrClient: ndgrClient,
          legacyCommentClient: FakeLegacyCommentClient(),
        );
        addTearDown(supervisor.dispose);
        final List<bool> seenDuringResolve = <bool>[];
        sessionWsClient.onConnectAndResolveEndpoints = () {
          seenDuringResolve.add(supervisor.hasStreamedSinceConnectionStart);
        };

        await _startAndDrain(supervisor);
        expect(supervisor.hasStreamedSinceConnectionStart, isTrue);

        // 放送終了イベントで正常に終わった場合は programinfo を呼び直さない。
        ndgrClient.emitBroadcastEnded();
        await _drainEventLoop();
        expect(supervisor.status, ConnectionStatus.ended);
        expect(seenDuringResolve, <bool>[false]);

        // 終了後にユーザーが接続し直すのは「終わった放送を開く」操作なので、
        // フラグは新しい接続の開始時に false へ戻る。
        sessionWsClient.queueConnectException(
          const SessionWsConnectException(
            SessionWsConnectFailureKind.broadcastEnded,
          ),
        );
        final bool restarted = supervisor.retryConnectionFromTerminal();
        await _drainEventLoop();

        expect(restarted, isTrue);
        expect(seenDuringResolve, <bool>[false, false]);
        expect(supervisor.status, ConnectionStatus.ended);
        expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
      },
    );

    test('hasStreamedSinceConnectionStart resets when the user stops and opens '
        'an ended broadcast', () async {
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(
            ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
          ),
        ],
      );
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);
      final List<bool> seenDuringResolve = <bool>[];
      sessionWsClient.onConnectAndResolveEndpoints = () {
        seenDuringResolve.add(supervisor.hasStreamedSinceConnectionStart);
      };

      await _startAndDrain(supervisor);
      expect(supervisor.hasStreamedSinceConnectionStart, isTrue);

      // 別の lv に切り替えるときは、いったん停止してから接続し直す。
      // 前の放送をライブで見ていた事実を、次の放送に持ち越してはいけない。
      expect(supervisor.stopByUser(), isTrue);
      await _drainEventLoop();
      sessionWsClient.queueConnectException(
        const SessionWsConnectException(
          SessionWsConnectFailureKind.broadcastEnded,
        ),
      );
      final bool restarted = await _startAndDrain(supervisor);

      expect(restarted, isTrue);
      expect(seenDuringResolve, <bool>[false, false]);
      expect(supervisor.status, ConnectionStatus.ended);
      expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
    });

    test('a reconnect of the previous program that ends after a restart does '
        'not end the new connection (#1048)', () async {
      final Uri oldUri = Uri.parse('https://example.com/api/view/v4/old');
      final Uri newUri = Uri.parse('https://example.com/api/view/v4/new');
      final Completer<SessionEndpoints> oldReconnect =
          Completer<SessionEndpoints>();
      final Completer<SessionEndpoints> newConnect =
          Completer<SessionEndpoints>();
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[],
      );
      sessionWsClient.resolveOverride = (int call) {
        switch (call) {
          case 1:
            return Future<SessionEndpoints>.value(
              SessionEndpoints(ndgrViewApiUri: oldUri),
            );
          case 2:
            return oldReconnect.future;
          default:
            return newConnect.future;
        }
      };
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) async {},
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      // The previous program drops and its reconnect waits on the lookup.
      final Future<bool> oldLoop = supervisor.onSessionWsDisconnected();
      await _drainEventLoop();
      expect(sessionWsClient.connectCalls, 2);

      // The user stops and opens another program.
      expect(supervisor.stopByUser(), isTrue);
      expect(await _startAndDrain(supervisor), isTrue);
      expect(sessionWsClient.connectCalls, 3);

      oldReconnect.completeError(
        const SessionWsConnectException(
          SessionWsConnectFailureKind.broadcastEnded,
        ),
      );
      expect(await oldLoop, isFalse);
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.connectingSessionWs);

      newConnect.complete(SessionEndpoints(ndgrViewApiUri: newUri));
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(ndgrClient.connectedUris, <Uri>[oldUri, newUri]);
    });

    test('endpoints of the previous program that arrive after a restart are '
        'not streamed (#1048)', () async {
      final Uri oldUri = Uri.parse('https://example.com/api/view/v4/old');
      final Uri newUri = Uri.parse('https://example.com/api/view/v4/new');
      final Completer<SessionEndpoints> oldConnect =
          Completer<SessionEndpoints>();
      final Completer<SessionEndpoints> newConnect =
          Completer<SessionEndpoints>();
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[],
      );
      sessionWsClient.resolveOverride = (int call) =>
          call == 1 ? oldConnect.future : newConnect.future;
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      await _startAndDrain(supervisor);
      expect(supervisor.stopByUser(), isTrue);
      await _startAndDrain(supervisor);

      oldConnect.complete(SessionEndpoints(ndgrViewApiUri: oldUri));
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.connectingSessionWs);
      expect(ndgrClient.connectCalls, 0);

      newConnect.complete(SessionEndpoints(ndgrViewApiUri: newUri));
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(ndgrClient.connectedUris, <Uri>[newUri]);
    });

    test('a lookup failure of the previous program after a restart does not '
        'fail the new connection (#1048)', () async {
      final Completer<SessionEndpoints> oldConnect =
          Completer<SessionEndpoints>();
      final Completer<SessionEndpoints> newConnect =
          Completer<SessionEndpoints>();
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[],
      );
      sessionWsClient.resolveOverride = (int call) =>
          call == 1 ? oldConnect.future : newConnect.future;
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: FakeNdgrClient(),
        legacyCommentClient: FakeLegacyCommentClient(),
      );
      addTearDown(supervisor.dispose);

      await _startAndDrain(supervisor);
      expect(supervisor.stopByUser(), isTrue);
      await _startAndDrain(supervisor);

      oldConnect.completeError(
        const SessionWsConnectException(
          SessionWsConnectFailureKind.connectFailed,
        ),
      );
      await _drainEventLoop();
      expect(supervisor.status, ConnectionStatus.connectingSessionWs);
      expect(supervisor.lastError, isNull);
    });

    test('a reconnect loop left from the previous program neither reconnects '
        'nor blocks the reconnect of the new connection (#1048)', () async {
      final Uri oldUri = Uri.parse('https://example.com/api/view/v4/old');
      final Uri newUri = Uri.parse('https://example.com/api/view/v4/new');
      final List<Completer<void>> delays = <Completer<void>>[];
      final FakeSessionWsClient sessionWsClient = FakeSessionWsClient(
        endpointsQueue: <SessionEndpoints>[
          SessionEndpoints(ndgrViewApiUri: oldUri),
          SessionEndpoints(ndgrViewApiUri: newUri),
        ],
      );
      final FakeNdgrClient ndgrClient = FakeNdgrClient();
      final ConnectionSupervisor supervisor = ConnectionSupervisor(
        sessionWsClient: sessionWsClient,
        ndgrClient: ndgrClient,
        legacyCommentClient: FakeLegacyCommentClient(),
        delayExecutor: (_) {
          final Completer<void> delay = Completer<void>();
          delays.add(delay);
          return delay.future;
        },
        jitterProvider: (_) => Duration.zero,
      );
      addTearDown(supervisor.dispose);

      await _startAndDrain(supervisor);
      final Future<bool> oldLoop = supervisor.onNdgrStreamStalled();
      await _drainEventLoop();
      expect(delays, hasLength(1));

      expect(supervisor.stopByUser(), isTrue);
      await _startAndDrain(supervisor);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);

      final Future<bool> newLoop = supervisor.onNdgrStreamStalled();
      await _drainEventLoop();
      expect(delays, hasLength(2));

      delays[0].complete();
      expect(await oldLoop, isFalse);
      expect(supervisor.status, ConnectionStatus.reconnecting);
      expect(ndgrClient.connectedUris, <Uri>[oldUri, newUri]);

      delays[1].complete();
      expect(await newLoop, isTrue);
      expect(supervisor.status, ConnectionStatus.streamingNdgr);
      expect(ndgrClient.connectedUris, <Uri>[oldUri, newUri, newUri]);
      expect(sessionWsClient.connectCalls, 2);
    });

    test('the limit of a whole attempt is above the sum of its steps '
        '(#1035)', () {
      expect(
        ConnectionAttemptTimeBudget.overall,
        greaterThan(ConnectionAttemptTimeBudget.stepsTotal),
      );
      expect(
        ConnectionAttemptTimeBudget.legacyConnect,
        lessThanOrEqualTo(
          ConnectionAttemptTimeBudget.ndgrConnect +
              ConnectionAttemptTimeBudget.ndgrResponse,
        ),
      );
    });

    test('an attempt that uses up every step limit is not cut off (#1035)', () {
      fakeAsync((FakeAsync async) {
        const Duration ndgrSteps = Duration(seconds: 30);
        final FakeSessionWsClient session =
            FakeSessionWsClient(endpointsQueue: <SessionEndpoints>[])
              ..resolveOverride = (_) => Future<SessionEndpoints>.delayed(
                ConnectionAttemptTimeBudget.stepsTotal - ndgrSteps,
                () => _ndgrEndpoints,
              );
        final FakeNdgrClient ndgr = FakeNdgrClient()
          ..connectOverride = (_) => Future<void>.delayed(ndgrSteps);
        final ConnectionSupervisor supervisor = _attemptSupervisor(
          session,
          ndgr,
        );

        supervisor.startConnection();
        async.elapse(ConnectionAttemptTimeBudget.stepsTotal);

        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        supervisor.dispose();
        async.flushMicrotasks();
        expect(async.nonPeriodicTimerCount, 0);
      });
    });

    test('first attempts that never answer end in FAILED, close the clients, '
        'and their late results are ignored (#1035)', () {
      fakeAsync((FakeAsync async) {
        final List<Completer<SessionEndpoints>> lookups =
            <Completer<SessionEndpoints>>[];
        final FakeSessionWsClient session =
            FakeSessionWsClient(endpointsQueue: <SessionEndpoints>[])
              ..resolveOverride = (_) {
                final Completer<SessionEndpoints> lookup =
                    Completer<SessionEndpoints>();
                lookups.add(lookup);
                return lookup.future;
              };
        final FakeNdgrClient ndgr = FakeNdgrClient();
        final ConnectionSupervisor supervisor = _attemptSupervisor(
          session,
          ndgr,
        );

        supervisor.startConnection();
        async.elapse(
          ConnectionAttemptTimeBudget.overall - const Duration(seconds: 1),
        );
        expect(supervisor.status, ConnectionStatus.connectingSessionWs);
        expect(lookups, hasLength(1));

        async.elapse(const Duration(seconds: 1));
        expect(lookups, hasLength(2));
        async.elapse(ConnectionAttemptTimeBudget.overall * 3);
        expect(lookups, hasLength(4));
        expect(supervisor.status, ConnectionStatus.failed);
        expect(supervisor.lastError, ConnectionErrorCode.sessionWsTimeout);
        // Once per timeout, and once at the start of each retry.
        expect(session.disconnectCalls, 4 + 3);

        for (final Completer<SessionEndpoints> lookup in lookups) {
          lookup.complete(_ndgrEndpoints);
        }
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.failed);
        expect(ndgr.connectCalls, 0);
        supervisor.dispose();
      });
    });

    for (final (
          String name,
          SessionEndpoints endpoints,
          ConnectionErrorCode expected,
        )
        in <(String, SessionEndpoints, ConnectionErrorCode)>[
          ('NDGR', _ndgrEndpoints, ConnectionErrorCode.ndgrStreamFailed),
          ('legacy', _legacyEndpoints, ConnectionErrorCode.legacyWsFailed),
        ]) {
      test('names the $name stream when connecting to it never ends '
          '(#1035)', () {
        fakeAsync((FakeAsync async) {
          final ConnectionSupervisor supervisor = ConnectionSupervisor(
            sessionWsClient: FakeSessionWsClient(
              endpointsQueue: <SessionEndpoints>[endpoints],
            ),
            ndgrClient: FakeNdgrClient()
              ..connectOverride = (_) => Completer<void>().future,
            legacyCommentClient: FakeLegacyCommentClient()
              ..connectOverride = (_) => Completer<void>().future,
          );

          supervisor.startConnection();
          async.elapse(ConnectionAttemptTimeBudget.overall);

          expect(supervisor.status, ConnectionStatus.reconnecting);
          expect(supervisor.lastError, expected);
          supervisor.dispose();
        });
      });
    }

    test('reconnects that never answer move on to the next attempt, ignore '
        'late results, and end in FAILED (#1035)', () {
      fakeAsync((FakeAsync async) {
        final List<Completer<SessionEndpoints>> lookups =
            <Completer<SessionEndpoints>>[];
        final FakeSessionWsClient session = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[],
        );
        session.resolveOverride = (int call) {
          if (call == 1) {
            return Future<SessionEndpoints>.value(_ndgrEndpoints);
          }
          final Completer<SessionEndpoints> lookup =
              Completer<SessionEndpoints>();
          lookups.add(lookup);
          return lookup.future;
        };
        final FakeNdgrClient ndgr = FakeNdgrClient();
        final ConnectionSupervisor supervisor = _attemptSupervisor(
          session,
          ndgr,
        );
        supervisor.startConnection();
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.streamingNdgr);

        session.emitDisconnected();
        async.flushMicrotasks();
        expect(lookups, hasLength(1));
        async.elapse(ConnectionAttemptTimeBudget.overall);
        expect(lookups, hasLength(2));
        expect(supervisor.status, ConnectionStatus.connectingSessionWs);

        // The first lookup answers while the second one is waiting.
        lookups.first.complete(_ndgrEndpoints);
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.connectingSessionWs);
        expect(ndgr.connectCalls, 1);

        async.elapse(ConnectionAttemptTimeBudget.overall * 8);
        expect(lookups, hasLength(9));
        expect(supervisor.status, ConnectionStatus.failed);
        supervisor.dispose();
      });
    });

    test('a stream that opens after its attempt timed out is ignored while '
        'waiting for the next attempt (#1035)', () {
      fakeAsync((FakeAsync async) {
        final Completer<void> lateConnect = Completer<void>();
        final FakeNdgrClient ndgr = FakeNdgrClient()
          ..connectOverride = (int call) =>
              call == 2 ? lateConnect.future : Future<void>.value();
        final ConnectionSupervisor supervisor = ConnectionSupervisor(
          sessionWsClient: FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[_ndgrEndpoints],
          ),
          ndgrClient: ndgr,
          legacyCommentClient: FakeLegacyCommentClient(),
          jitterProvider: (_) => Duration.zero,
        );
        supervisor.startConnection();
        async.flushMicrotasks();

        ndgr.emitStalled();
        async.elapse(
          supervisor.backoffDelayForAttempt(1) +
              ConnectionAttemptTimeBudget.overall,
        );
        expect(ndgr.connectCalls, 2);
        expect(supervisor.status, ConnectionStatus.reconnecting);

        lateConnect.complete();
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.reconnecting);

        async.elapse(supervisor.backoffDelayForAttempt(2));
        expect(ndgr.connectCalls, 3);
        expect(supervisor.status, ConnectionStatus.streamingNdgr);
        supervisor.dispose();
      });
    });

    test('an attempt that ends after dispose changes nothing (#1035)', () {
      fakeAsync((FakeAsync async) {
        final Completer<SessionEndpoints> lookup =
            Completer<SessionEndpoints>();
        final ConnectionSupervisor supervisor = _attemptSupervisor(
          FakeSessionWsClient(endpointsQueue: <SessionEndpoints>[])
            ..resolveOverride = (_) => lookup.future,
          FakeNdgrClient(),
        );
        supervisor.startConnection();
        async.flushMicrotasks();

        supervisor.dispose();
        lookup.completeError(StateError('closed'));
        async.flushMicrotasks();

        expect(supervisor.status, ConnectionStatus.connectingSessionWs);
      });
    });

    test('an attempt that fails after the user stopped keeps USER_STOPPED '
        '(#1035)', () {
      fakeAsync((FakeAsync async) {
        final Completer<SessionEndpoints> lookup =
            Completer<SessionEndpoints>();
        final FakeSessionWsClient session = FakeSessionWsClient(
          endpointsQueue: <SessionEndpoints>[],
        );
        session.resolveOverride = (int call) => call == 1
            ? Future<SessionEndpoints>.value(_ndgrEndpoints)
            : lookup.future;
        final ConnectionSupervisor supervisor = _attemptSupervisor(
          session,
          FakeNdgrClient(),
        );
        supervisor.startConnection();
        async.flushMicrotasks();
        session.emitDisconnected();
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.connectingSessionWs);

        supervisor.stopByUser();
        lookup.completeError(StateError('closed'));
        async.flushMicrotasks();

        expect(supervisor.status, ConnectionStatus.stopped);
        expect(supervisor.lastError, ConnectionErrorCode.userStopped);
        supervisor.dispose();
      });
    });

    group('disconnect for an unknown reason (#1037)', () {
      /// Runs [body] with a supervisor that is receiving from NDGR. Every
      /// wait before a reconnect really passes the time.
      void run(
        void Function(
          FakeAsync async,
          ConnectionSupervisor supervisor,
          FakeSessionWsClient session,
          FakeNdgrClient ndgr,
        )
        body,
      ) {
        fakeAsync((FakeAsync async) {
          final FakeSessionWsClient session = FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[],
          )..resolveOverride = (_) async => _ndgrEndpoints;
          final FakeNdgrClient ndgr = FakeNdgrClient();
          final ConnectionSupervisor supervisor = ConnectionSupervisor(
            sessionWsClient: session,
            ndgrClient: ndgr,
            legacyCommentClient: FakeLegacyCommentClient(),
            jitterProvider: (_) => Duration.zero,
          )..startConnection();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.streamingNdgr);
          body(async, supervisor, session, ndgr);
          supervisor.dispose();
        });
      }

      void expectFailedForGood(
        FakeAsync async,
        ConnectionSupervisor supervisor,
        FakeSessionWsClient session,
        FakeNdgrClient ndgr,
      ) {
        async.flushMicrotasks();
        expect(supervisor.status, ConnectionStatus.failed);
        expect(
          supervisor.lastError,
          ConnectionErrorCode.unknownDisconnectReason,
        );
        final int sessionConnects = session.connectCalls;
        final int ndgrConnects = ndgr.connectCalls;
        async.elapse(const Duration(minutes: 5));
        expect(supervisor.status, ConnectionStatus.failed);
        expect(
          supervisor.lastError,
          ConnectionErrorCode.unknownDisconnectReason,
        );
        expect(session.connectCalls, sessionConnects);
        expect(ndgr.connectCalls, ndgrConnects);
      }

      test('while receiving: fails, closes everything, does not reconnect, '
          'and can be started again by hand', () {
        run((async, supervisor, session, ndgr) {
          session.emitUnknownDisconnectReason();
          expectFailedForGood(async, supervisor, session, ndgr);
          expect(session.disconnectCalls, 1);
          expect(ndgr.disconnectCalls, 1);
          expect(supervisor.reconnectCount, 0);

          expect(supervisor.retryConnectionFromTerminal(), isTrue);
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.streamingNdgr);
        });
      });

      test('while waiting to reopen the comment stream: gives that up', () {
        run((async, supervisor, session, ndgr) {
          ndgr.emitDisconnected();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.reconnecting);

          session.emitUnknownDisconnectReason();
          expectFailedForGood(async, supervisor, session, ndgr);
          expect(ndgr.connectCalls, 1);
        });
      });

      test('while the comment stream is being reopened: a late success is '
          'ignored', () {
        run((async, supervisor, session, ndgr) {
          final Completer<void> reopening = Completer<void>();
          ndgr.connectOverride = (_) => reopening.future;
          ndgr.emitDisconnected();
          async.elapse(const Duration(seconds: 1));
          expect(ndgr.connectCalls, 2);

          session.emitUnknownDisconnectReason();
          async.flushMicrotasks();
          reopening.complete();
          expectFailedForGood(async, supervisor, session, ndgr);
        });
      });

      test('while reconnecting through the session WebSocket: stops at that '
          'attempt', () {
        run((async, supervisor, session, ndgr) {
          session.resolveOverride = (_) async =>
              throw const SessionWsConnectException(
                SessionWsConnectFailureKind.unknownDisconnectReason,
              );
          session.emitDisconnected();
          async.elapse(const Duration(seconds: 1));
          expect(session.connectCalls, 2);
          expectFailedForGood(async, supervisor, session, ndgr);
        });
      });

      test('after the user stopped: stays STOPPED', () {
        run((async, supervisor, session, ndgr) {
          supervisor.stopByUser();
          session.emitUnknownDisconnectReason();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.stopped);
        });
      });
    });

    group('first connection retry (#1035)', () {
      const SessionWsConnectException temporaryFailure =
          SessionWsConnectException(SessionWsConnectFailureKind.connectFailed);

      /// Runs [body] with a supervisor whose session client answers call
      /// number `call` (1-based) with [resolve].
      void run(
        Future<SessionEndpoints> Function(int call) resolve,
        void Function(
          FakeAsync async,
          ConnectionSupervisor supervisor,
          FakeSessionWsClient session,
          FakeNdgrClient ndgr,
          List<int> delaySeconds,
        )
        body,
      ) {
        fakeAsync((FakeAsync async) {
          final FakeSessionWsClient session = FakeSessionWsClient(
            endpointsQueue: <SessionEndpoints>[],
          )..resolveOverride = resolve;
          final FakeNdgrClient ndgr = FakeNdgrClient();
          final List<int> delaySeconds = <int>[];
          final ConnectionSupervisor supervisor = ConnectionSupervisor(
            sessionWsClient: session,
            ndgrClient: ndgr,
            legacyCommentClient: FakeLegacyCommentClient(),
            delayExecutor: (Duration delay) {
              delaySeconds.add(delay.inSeconds);
              return Future<void>.delayed(delay);
            },
            jitterProvider: (_) => Duration.zero,
          );
          body(async, supervisor, session, ndgr, delaySeconds);
          supervisor.dispose();
        });
      }

      test('connects on a retry after temporary failures', () {
        run(
          (int call) async =>
              call <= 2 ? throw temporaryFailure : _ndgrEndpoints,
          (async, supervisor, session, ndgr, delaySeconds) {
            supervisor.startConnection();
            expect(supervisor.firstConnectRetryCount, 0);
            async.flushMicrotasks();
            expect(supervisor.status, ConnectionStatus.reconnecting);
            expect(supervisor.firstConnectRetryCount, 1);

            async.elapse(const Duration(seconds: 1));
            expect(session.connectCalls, 2);
            expect(supervisor.firstConnectRetryCount, 2);

            async.elapse(const Duration(seconds: 2));
            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            expect(supervisor.firstConnectRetryCount, 0);
            expect(supervisor.reconnectCount, 0);
            expect(delaySeconds, <int>[1, 2]);
          },
        );
      });

      test('refuses a post while a retry is being waited for, and sends it '
          'once connected', () {
        run(
          (int call) async =>
              call == 1 ? throw temporaryFailure : _ndgrEndpoints,
          (async, supervisor, session, ndgr, delaySeconds) {
            final List<CommentPostResult> results = <CommentPostResult>[];
            void post() {
              unawaited(
                supervisor
                    .postComment(text: 'a', vpos: 0, isAnonymous: false)
                    .then(results.add),
              );
              async.flushMicrotasks();
            }

            supervisor.startConnection();
            async.flushMicrotasks();
            expect(supervisor.status, ConnectionStatus.reconnecting);
            post();
            expect(results.single.errorCode, CommentPostErrorCode.networkError);
            expect(session.postCalls, 0);

            async.elapse(const Duration(seconds: 1));
            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            post();
            expect(session.postCalls, 1);
          },
        );
      });

      test('gives up after 3 retries, and a new start gets 3 again', () {
        run((_) async => throw temporaryFailure, (
          async,
          supervisor,
          session,
          ndgr,
          delaySeconds,
        ) {
          supervisor.startConnection();
          async.elapse(const Duration(minutes: 1));
          expect(supervisor.status, ConnectionStatus.failed);
          expect(
            supervisor.lastError,
            ConnectionErrorCode.sessionWsConnectFailed,
          );
          expect(supervisor.firstConnectRetryCount, 0);
          expect(session.connectCalls, 4);

          supervisor.retryConnectionFromTerminal();
          async.elapse(const Duration(minutes: 1));
          expect(session.connectCalls, 8);
          expect(delaySeconds, <int>[1, 2, 4, 1, 2, 4]);
        });
      });

      for (final (
            SessionWsConnectFailureKind kind,
            ConnectionStatus status,
            ConnectionErrorCode code,
          )
          in <
            (SessionWsConnectFailureKind, ConnectionStatus, ConnectionErrorCode)
          >[
            (
              SessionWsConnectFailureKind.programNotFound,
              ConnectionStatus.failed,
              ConnectionErrorCode.programNotFound,
            ),
            (
              SessionWsConnectFailureKind.loginRequired,
              ConnectionStatus.failed,
              ConnectionErrorCode.loginRequired,
            ),
            (
              SessionWsConnectFailureKind.notWatchable,
              ConnectionStatus.failed,
              ConnectionErrorCode.notWatchable,
            ),
            (
              SessionWsConnectFailureKind.unknownDisconnectReason,
              ConnectionStatus.failed,
              ConnectionErrorCode.unknownDisconnectReason,
            ),
            (
              SessionWsConnectFailureKind.broadcastEnded,
              ConnectionStatus.ended,
              ConnectionErrorCode.broadcastEnded,
            ),
          ]) {
        test('${kind.name} ends at once without a retry', () {
          run((_) async => throw SessionWsConnectException(kind), (
            async,
            supervisor,
            session,
            ndgr,
            delaySeconds,
          ) {
            supervisor.startConnection();
            async.flushMicrotasks();
            expect(supervisor.status, status);
            expect(supervisor.lastError, code);

            async.elapse(const Duration(minutes: 1));
            expect(session.connectCalls, 1);
            expect(delaySeconds, isEmpty);
          });
        });
      }

      test('stops at once when the user stops while waiting', () {
        run((_) async => throw temporaryFailure, (
          async,
          supervisor,
          session,
          ndgr,
          delaySeconds,
        ) {
          supervisor.startConnection();
          async.flushMicrotasks();
          supervisor.stopByUser();
          expect(supervisor.status, ConnectionStatus.stopped);
          expect(supervisor.firstConnectRetryCount, 0);

          async.elapse(const Duration(minutes: 1));
          expect(supervisor.status, ConnectionStatus.stopped);
          expect(session.connectCalls, 1);
        });
      });

      test('a stop from a listener of the retry is kept', () {
        run((_) async => throw temporaryFailure, (
          async,
          supervisor,
          session,
          ndgr,
          delaySeconds,
        ) {
          supervisor.addListener(() {
            if (supervisor.status == ConnectionStatus.reconnecting) {
              supervisor.stopByUser();
            }
          });
          supervisor.startConnection();
          async.elapse(const Duration(minutes: 1));
          expect(supervisor.status, ConnectionStatus.stopped);
          expect(session.connectCalls, 1);
          expect(session.disconnectCalls, 1);
        });
      });

      test('a program switch while waiting leaves only the new connection', () {
        run(
          (int call) async =>
              call == 1 ? throw temporaryFailure : _ndgrEndpoints,
          (async, supervisor, session, ndgr, delaySeconds) {
            supervisor.startConnection();
            async.flushMicrotasks();
            supervisor.stopByUser();
            supervisor.startConnection();
            async.elapse(const Duration(minutes: 1));

            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            expect(session.connectCalls, 2);
            expect(ndgr.connectCalls, 1);
          },
        );
      });

      test('retries do not use up the 9 reconnects while watching, which go '
          'on for any reason', () {
        run(
          (int call) async => switch (call) {
            1 || 2 || 3 => throw temporaryFailure,
            4 => _ndgrEndpoints,
            _ => throw const SessionWsConnectException(
              SessionWsConnectFailureKind.programNotFound,
            ),
          },
          (async, supervisor, session, ndgr, delaySeconds) {
            supervisor.startConnection();
            async.elapse(const Duration(seconds: 7));
            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            expect(delaySeconds, <int>[1, 2, 4]);

            delaySeconds.clear();
            session.emitDisconnected();
            async.flushMicrotasks();
            expect(supervisor.firstConnectRetryCount, 0);
            async.elapse(const Duration(minutes: 5));
            expect(supervisor.status, ConnectionStatus.failed);
            expect(delaySeconds, <int>[1, 2, 4, 6, 8, 10, 15, 20, 30]);
          },
        );
      });

      test('a session WebSocket drop while the stream opens is one failed '
          'attempt', () {
        run((_) async => _ndgrEndpoints, (
          async,
          supervisor,
          session,
          ndgr,
          delaySeconds,
        ) {
          final Completer<void> firstStream = Completer<void>();
          ndgr.connectOverride = (int call) =>
              call == 1 ? firstStream.future : Future<void>.value();
          supervisor.startConnection();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.resolvingEndpoints);

          session.emitDisconnected();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.reconnecting);
          expect(supervisor.firstConnectRetryCount, 1);
          expect(supervisor.reconnectCount, 0);
          expect(ndgr.disconnectCalls, 1);

          // The stream of the abandoned attempt opens during the wait.
          firstStream.complete();
          async.flushMicrotasks();
          expect(supervisor.status, ConnectionStatus.reconnecting);

          async.elapse(const Duration(seconds: 1));
          expect(supervisor.status, ConnectionStatus.streamingNdgr);
          expect(session.connectCalls, 2);
          expect(ndgr.connectCalls, 2);
          expect(delaySeconds, <int>[1]);
        });
      });

      test('a drop reported together with the failed attempt counts once', () {
        // Created inside [run], so that its callbacks use the fake time.
        late final Completer<SessionEndpoints> lookup;
        run(
          (int call) => call == 1
              ? (lookup = Completer<SessionEndpoints>()).future
              : Future<SessionEndpoints>.value(_ndgrEndpoints),
          (async, supervisor, session, ndgr, delaySeconds) {
            supervisor.startConnection();
            async.flushMicrotasks();
            session.emitDisconnected();
            lookup.completeError(temporaryFailure);
            session.emitDisconnected();
            async.flushMicrotasks();
            expect(supervisor.firstConnectRetryCount, 1);

            async.elapse(const Duration(minutes: 1));
            expect(supervisor.status, ConnectionStatus.streamingNdgr);
            expect(session.connectCalls, 2);
            expect(delaySeconds, <int>[1]);
          },
        );
      });
    });
  });
}

/// Retries without waiting, so that only the attempts themselves take time.
ConnectionSupervisor _attemptSupervisor(
  FakeSessionWsClient session,
  FakeNdgrClient ndgr,
) {
  return ConnectionSupervisor(
    sessionWsClient: session,
    ndgrClient: ndgr,
    legacyCommentClient: FakeLegacyCommentClient(),
    delayExecutor: (_) async {},
    jitterProvider: (_) => Duration.zero,
  );
}

Future<bool> _startAndDrain(ConnectionSupervisor supervisor) async {
  final bool started = supervisor.startConnection();
  await _drainEventLoop();
  return started;
}

Future<void> _drainEventLoop() async {
  for (int i = 0; i < 6; i += 1) {
    await Future<void>.delayed(Duration.zero);
  }
}

final SessionEndpoints _ndgrEndpoints = SessionEndpoints(
  ndgrViewApiUri: Uri.parse('https://example.com/api/view/v4/stream'),
);
final SessionEndpoints _legacyEndpoints = SessionEndpoints(
  legacyWsUrl: Uri.parse('wss://example.com/legacy'),
);

/// A supervisor that is already streaming, driven by fake time (Issue #1030).
class _StabilityHarness {
  _StabilityHarness(this.async, SessionEndpoints endpoints) {
    session.resolveOverride = (_) => Future<SessionEndpoints>.value(endpoints);
    supervisor = ConnectionSupervisor(
      sessionWsClient: session,
      ndgrClient: ndgr,
      legacyCommentClient: legacy,
      delayExecutor: (Duration delay) {
        delaySeconds.add(delay.inSeconds);
        return Future<void>.delayed(delay);
      },
      jitterProvider: (_) => Duration.zero,
    );
    supervisor.startConnection();
    async.flushMicrotasks();
    _expectStreaming();
  }

  final FakeAsync async;
  final FakeSessionWsClient session = FakeSessionWsClient(
    endpointsQueue: <SessionEndpoints>[],
  );
  final FakeNdgrClient ndgr = FakeNdgrClient();
  final FakeLegacyCommentClient legacy = FakeLegacyCommentClient();
  final List<int> delaySeconds = <int>[];
  late final ConnectionSupervisor supervisor;

  /// Runs [drop] and waits just long enough for the next stream to open.
  void dropAndReconnect(void Function() drop) {
    final int before = delaySeconds.length;
    drop();
    async.flushMicrotasks();
    expect(supervisor.status, ConnectionStatus.reconnecting);
    expect(delaySeconds, hasLength(before + 1));
    async.elapse(Duration(seconds: delaySeconds.last));
    _expectStreaming();
  }

  void disposeAndExpectNoTimers() {
    supervisor.dispose();
    async.flushMicrotasks();
    expect(async.nonPeriodicTimerCount, 0);
  }

  void _expectStreaming() {
    expect(
      supervisor.status,
      anyOf(ConnectionStatus.streamingNdgr, ConnectionStatus.streamingLegacy),
    );
  }
}

class FakeSessionWsClient implements SessionWsClient {
  FakeSessionWsClient({
    required this.endpointsQueue,
    List<Object>? connectExceptions,
  }) : _connectExceptions = connectExceptions ?? <Object>[];

  final List<SessionEndpoints> endpointsQueue;
  final List<Object> _connectExceptions;
  final StreamController<SessionWsEvent> _eventsController =
      StreamController<SessionWsEvent>.broadcast();

  int connectCalls = 0;
  int disconnectCalls = 0;
  int postCalls = 0;

  /// Invoked at the start of every [connectAndResolveEndpoints] call so a
  /// test can observe supervisor state at the moment endpoint resolution
  /// runs (the app reads supervisor state from the same point).
  void Function()? onConnectAndResolveEndpoints;

  /// When set, answers call number `connectCalls` (1-based) in place of
  /// the queues, so a test can hold one lookup open (Issue #1048).
  Future<SessionEndpoints> Function(int call)? resolveOverride;

  @override
  Stream<SessionWsEvent> get events => _eventsController.stream;

  @override
  Future<SessionEndpoints> connectAndResolveEndpoints() async {
    connectCalls += 1;
    onConnectAndResolveEndpoints?.call();
    final Future<SessionEndpoints> Function(int call)? override =
        resolveOverride;
    if (override != null) {
      return override(connectCalls);
    }
    if (_connectExceptions.isNotEmpty) {
      throw _connectExceptions.removeAt(0);
    }
    if (endpointsQueue.isEmpty) {
      throw StateError('No endpoints configured');
    }
    return endpointsQueue.removeAt(0);
  }

  @override
  Future<CommentPostResult> postComment({
    required String text,
    required int vpos,
    required bool isAnonymous,
  }) async {
    postCalls += 1;
    return const CommentPostResult(success: true);
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
  }

  void queueConnectException(Object exception) {
    _connectExceptions.add(exception);
  }

  void emitDisconnected() {
    _eventsController.add(
      const SessionWsEvent(SessionWsEventType.disconnected),
    );
  }

  void emitBroadcastEnded() {
    _eventsController.add(
      const SessionWsEvent(SessionWsEventType.broadcastEnded),
    );
  }

  /// Like the adapter in `main.dart`: the client closes itself after the
  /// message, which adds a plain `disconnected`.
  void emitUnknownDisconnectReason() {
    _eventsController.add(
      const SessionWsEvent(SessionWsEventType.unknownDisconnectReason),
    );
    emitDisconnected();
  }
}

class FakeNdgrClient implements NdgrClient {
  FakeNdgrClient({List<bool>? connectResults})
    : _connectResults = connectResults ?? <bool>[];

  final List<bool> _connectResults;
  final StreamController<NdgrEvent> _eventsController =
      StreamController<NdgrEvent>.broadcast();
  final List<Uri> connectedUris = <Uri>[];
  final List<NdgrResumeCursor?> connectedResumeCursors = <NdgrResumeCursor?>[];
  int connectCalls = 0;
  int disconnectCalls = 0;

  /// When set, answers call number `connectCalls` (1-based) in place of
  /// `connectResults`, so a test can hold one connect open.
  Future<void> Function(int call)? connectOverride;

  @override
  Stream<NdgrEvent> get events => _eventsController.stream;

  @override
  Future<void> connect(Uri viewApiUri, {NdgrResumeCursor? resumeCursor}) async {
    connectCalls += 1;
    connectedUris.add(viewApiUri);
    connectedResumeCursors.add(resumeCursor);

    final Future<void> Function(int call)? override = connectOverride;
    if (override != null) {
      return override(connectCalls);
    }
    if (_connectResults.isEmpty) {
      return;
    }

    final bool shouldSucceed = _connectResults.removeAt(0);
    if (!shouldSucceed) {
      throw StateError('NDGR connect failed');
    }
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
  }

  void emitDisconnected() {
    _eventsController.add(const NdgrEvent(NdgrEventType.disconnected));
  }

  void emitStalled({NdgrResumeCursor? resumeCursor}) {
    _eventsController.add(
      NdgrEvent(NdgrEventType.stalled, resumeCursor: resumeCursor),
    );
  }

  void emitBroadcastEnded() {
    _eventsController.add(const NdgrEvent(NdgrEventType.broadcastEnded));
  }

  void emitLiveMessage() {
    _eventsController.add(const NdgrEvent(NdgrEventType.liveMessageReceived));
  }
}

class FakeLegacyCommentClient implements LegacyCommentClient {
  FakeLegacyCommentClient({List<bool>? connectResults})
    : _connectResults = connectResults ?? <bool>[];

  final List<bool> _connectResults;
  final StreamController<LegacyCommentEvent> _eventsController =
      StreamController<LegacyCommentEvent>.broadcast();
  final List<Uri> connectedUris = <Uri>[];
  int connectCalls = 0;
  int disconnectCalls = 0;

  /// See [FakeNdgrClient.connectOverride].
  Future<void> Function(int call)? connectOverride;

  @override
  Stream<LegacyCommentEvent> get events => _eventsController.stream;

  @override
  Future<void> connect(Uri wsUrl) async {
    connectCalls += 1;
    connectedUris.add(wsUrl);

    final Future<void> Function(int call)? override = connectOverride;
    if (override != null) {
      return override(connectCalls);
    }
    if (_connectResults.isEmpty) {
      return;
    }

    final bool shouldSucceed = _connectResults.removeAt(0);
    if (!shouldSucceed) {
      // The real client reports a failed connect on both paths.
      emitDisconnected();
      throw StateError('legacy connect failed');
    }
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
  }

  void emitDisconnected() {
    _eventsController.add(
      const LegacyCommentEvent(LegacyCommentEventType.disconnected),
    );
  }

  void emitLiveMessage() {
    _eventsController.add(
      const LegacyCommentEvent(LegacyCommentEventType.liveMessageReceived),
    );
  }
}

/// Runs the production client behind the same event mapping as the adapter in
/// `main.dart`, which is private: every client error becomes `disconnected`.
class _RealLegacyCommentClient implements LegacyCommentClient {
  _RealLegacyCommentClient(legacy_impl.LegacyWebSocketConnector connector)
    : _client = legacy_impl.LegacyCommentClient(webSocketConnector: connector);

  final legacy_impl.LegacyCommentClient _client;

  @override
  Stream<LegacyCommentEvent> get events => _client.errors.map(
    (_) => const LegacyCommentEvent(LegacyCommentEventType.disconnected),
  );

  @override
  Future<void> connect(Uri wsUrl) => _client.connect(wsUrl.toString());

  @override
  Future<void> disconnect() => _client.disconnect();

  Future<void> dispose() => _client.dispose();
}
