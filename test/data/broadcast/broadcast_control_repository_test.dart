import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comerune/data/broadcast/broadcast_control_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BroadcastControlRepository', () {
    group('startBroadcast', () {
      test('sends PUT with on_air state and returns success', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'start_time': 1711896400,
            'end_time': 1711900000,
          },
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isTrue);
        expect(result.startTime, 1711896400);
        expect(result.endTime, 1711900000);

        expect(httpClient.requests, hasLength(1));
        final _CapturedRequest request = httpClient.requests[0];
        expect(request.method, 'PUT');
        expect(
          request.uri.toString(),
          'https://live2.nicovideo.jp/watch/lv345678901/segment',
        );
        expect(request.headers['X-Niconico-Session'], 'test_session');
        expect(request.body, jsonEncode(<String, String>{'state': 'on_air'}));

        repository.dispose();
      });

      test('returns error on HTTP 403', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 403;
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 403, 'errorCode': 'FORBIDDEN'},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, 'FORBIDDEN');

        repository.dispose();
      });

      test('returns error when programId is empty', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: '',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.invalidParams);
        expect(httpClient.requests, isEmpty);

        repository.dispose();
      });

      test('returns error when userSession is empty', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: '',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.invalidParams);
        expect(httpClient.requests, isEmpty);

        repository.dispose();
      });

      test('returns NETWORK_ERROR on exception', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.shouldThrowOnRequest = true;

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.networkError);

        repository.dispose();
      });
    });

    group('endBroadcast', () {
      test('sends PUT with end state and returns success', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{'end_time': 1711900000},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.endBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isTrue);
        expect(result.endTime, 1711900000);

        expect(httpClient.requests, hasLength(1));
        final _CapturedRequest request = httpClient.requests[0];
        expect(request.method, 'PUT');
        expect(request.body, jsonEncode(<String, String>{'state': 'end'}));

        repository.dispose();
      });

      test('returns isAlreadyEnded on HTTP 409', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 409;
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 409, 'errorCode': 'CONFLICT'},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.endBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.isAlreadyEnded, isTrue);

        repository.dispose();
      });
    });

    group('extendBroadcast', () {
      test('sends POST with minutes and returns success', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{'end_time': 1711903600},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.extendBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
          minutes: 30,
        );

        expect(result.success, isTrue);
        expect(result.endTime, 1711903600);

        expect(httpClient.requests, hasLength(1));
        final _CapturedRequest request = httpClient.requests[0];
        expect(request.method, 'POST');
        expect(
          request.uri.toString(),
          'https://live2.nicovideo.jp/watch/lv345678901/extension',
        );
        expect(request.body, jsonEncode(<String, int>{'minutes': 30}));

        repository.dispose();
      });

      test('returns error when params are empty', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.extendBroadcast(
          programId: '',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.invalidParams);

        repository.dispose();
      });

      test('rejects empty programId before non-positive minutes so the caller '
          "hears 'required' first", () async {
        // Regression lock: the validation order is "ID fields first, payload
        // second". If the order ever flips back (minutes-first), this test
        // catches it — the error message would switch to
        // 'minutes must be strictly positive'.
        final _FakeHttpClient httpClient = _FakeHttpClient();
        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.extendBroadcast(
          programId: '',
          userSession: 'test_session',
          minutes: -1,
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.invalidParams);
        expect(
          result.errorMessage,
          'programId and userSession are required',
          reason:
              'ID-field rejection must take priority over payload '
              'rejection when both are bad',
        );
        expect(httpClient.requests, isEmpty);

        repository.dispose();
      });

      test('rejects non-positive minutes values', () async {
        for (final int bad in <int>[0, -1, -30, -2147483648]) {
          final _FakeHttpClient httpClient = _FakeHttpClient();
          final BroadcastControlRepository repository =
              BroadcastControlRepository(httpClient: httpClient);

          final BroadcastControlResult result = await repository
              .extendBroadcast(
                programId: 'lv345678901',
                userSession: 'test_session',
                minutes: bad,
              );

          expect(result.success, isFalse, reason: 'minutes=$bad');
          expect(
            result.errorCode,
            BroadcastControlErrorCode.invalidParams,
            reason: 'minutes=$bad',
          );
          // No HTTP traffic should leave the client for a client-side
          // rejection.
          expect(httpClient.requests, isEmpty, reason: 'minutes=$bad');

          repository.dispose();
        }
      });

      test('accepts arbitrary positive minutes without client-side upper '
          'bound (server decides)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{'end_time': 1711903600},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        // 720 minutes (12h) is unrealistic for niconico today but the client
        // deliberately leaves the ceiling to the server so a server-side
        // policy change does not require a client release.
        final BroadcastControlResult result = await repository.extendBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
          minutes: 720,
        );

        expect(result.success, isTrue);
        expect(httpClient.requests.single.body, contains('720'));

        repository.dispose();
      });
      test(
        'tells a refusal from an error that leaves the result unknown',
        () async {
          const Map<int, BroadcastControlOutcome> outcomes =
              <int, BroadcastControlOutcome>{
                302: BroadcastControlOutcome.unknown,
                400: BroadcastControlOutcome.rejected,
                401: BroadcastControlOutcome.rejected,
                403: BroadcastControlOutcome.rejected,
                404: BroadcastControlOutcome.rejected,
                408: BroadcastControlOutcome.unknown,
                409: BroadcastControlOutcome.rejected,
                429: BroadcastControlOutcome.rejected,
                499: BroadcastControlOutcome.rejected,
                500: BroadcastControlOutcome.unknown,
                504: BroadcastControlOutcome.unknown,
              };
          for (final MapEntry<int, BroadcastControlOutcome> entry
              in outcomes.entries) {
            final BroadcastControlResult result = await _extend(
              _FakeHttpClient()
                ..responseStatusCode = entry.key
                ..responseBody = '{}',
            );

            expect(result.success, isFalse, reason: 'HTTP ${entry.key}');
            expect(result.outcome, entry.value, reason: 'HTTP ${entry.key}');
          }
        },
      );

      test('keeps a refusal when its body has unexpected types', () async {
        final BroadcastControlResult result = await _extend(
          _FakeHttpClient()
            ..responseStatusCode = 403
            ..responseBody = jsonEncode(<String, Object?>{
              'meta': <String, Object?>{'errorCode': 1, 'errorMessage': 2},
              'data': <String, Object?>{'message': 3},
            }),
        );

        expect(result.outcome, BroadcastControlOutcome.rejected);
        expect(result.errorCode, BroadcastControlErrorCode.forbidden);
      });

      test('tells the limit from other refusals by the message', () async {
        Future<BroadcastControlResult> answer(
          String message, {
          int status = 403,
        }) => _extend(
          _FakeHttpClient()
            ..responseStatusCode = status
            ..responseBody = jsonEncode(<String, Object?>{
              'meta': <String, Object?>{
                'status': status,
                'errorCode': 'FORBIDDEN',
                'errorMessage': message,
              },
            }),
        );

        for (final String message in <String>[
          'これ以上番組を延長できません',
          'これ以上、番組を延長することはできません。',
          'これ以上の延長は出来ません',
        ]) {
          final BroadcastControlResult result = await answer(message);
          expect(
            result.errorCode,
            BroadcastControlErrorCode.extensionLimit,
            reason: message,
          );
          expect(result.outcome, BroadcastControlOutcome.rejected);
        }
        for (final String message in <String>[
          '',
          '番組を延長できません',
          '番組を延長する権限がありません',
          '権限がないため、これ以上延長できません',
          'これ以上コメントできません',
        ]) {
          expect(
            (await answer(message)).errorCode,
            BroadcastControlErrorCode.forbidden,
            reason: message,
          );
        }

        // It may have gone through all the same.
        final BroadcastControlResult unknown = await answer(
          'これ以上番組を延長できません',
          status: 500,
        );
        expect(unknown.errorCode, BroadcastControlErrorCode.forbidden);
        expect(unknown.outcome, BroadcastControlOutcome.unknown);
      });

      test('reports notSent when the request never left the device', () async {
        final BroadcastControlResult connectFailed = await _extend(
          _FakeHttpClient()..shouldThrowOnRequest = true,
        );
        expect(connectFailed.outcome, BroadcastControlOutcome.notSent);
        expect(connectFailed.errorCode, BroadcastControlErrorCode.networkError);

        for (final ({String programId, String userSession, int minutes}) input
            in <({String programId, String userSession, int minutes})>[
              (programId: '', userSession: 'test_session', minutes: 30),
              (programId: 'lv1/x', userSession: 'test_session', minutes: 30),
              (programId: 'lv1', userSession: 'test_session', minutes: 0),
            ]) {
          final BroadcastControlResult result = await _extend(
            _FakeHttpClient(),
            programId: input.programId,
            userSession: input.userSession,
            minutes: input.minutes,
          );
          expect(
            result.outcome,
            BroadcastControlOutcome.notSent,
            reason: '$input',
          );
        }
      });

      test('reports unknown when the response is lost after sending', () async {
        final Completer<void> never = Completer<void>();
        final Map<String, _FakeHttpClient> clients = <String, _FakeHttpClient>{
          'no response': _FakeHttpClient()..pendingCompleter = never,
          'no body': _FakeHttpClient()..bodyStallCompleter = never,
          'disconnected': _FakeHttpClient()..shouldThrowOnClose = true,
        };
        for (final MapEntry<String, _FakeHttpClient> entry in clients.entries) {
          final BroadcastControlResult result = await _extend(entry.value);

          expect(result.success, isFalse, reason: entry.key);
          expect(
            result.outcome,
            BroadcastControlOutcome.unknown,
            reason: entry.key,
          );
        }
      });

      test('reports unknown when a success response cannot be read', () async {
        for (final String body in <String>[
          '<html></html>',
          '{"data":{"end_time":"1711903600"}}',
          '{"data":{"end_time":1711903600.5}}',
          '{"data":{"end_time":{}}}',
        ]) {
          final BroadcastControlResult result = await _extend(
            _FakeHttpClient()..responseBody = body,
          );

          expect(result.success, isFalse, reason: body);
          expect(result.outcome, BroadcastControlOutcome.unknown, reason: body);
          expect(
            result.errorCode,
            BroadcastControlErrorCode.networkError,
            reason: body,
          );
        }
      });

      test('reports accepted without an end time when it is absent', () async {
        for (final String body in <String>[
          '[]',
          '{}',
          '{"data":{"end_time":null}}',
        ]) {
          final BroadcastControlResult result = await _extend(
            _FakeHttpClient()..responseBody = body,
          );

          expect(
            result.outcome,
            BroadcastControlOutcome.accepted,
            reason: body,
          );
          expect(result.endTime, isNull, reason: body);
        }
      });
    });

    group('request timeout (#485)', () {
      test('returns NETWORK_ERROR and aborts the request when startBroadcast '
          'stalls beyond timeout', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.pendingCompleter = Completer<void>();
        httpClient.responseStatusCode = 200;
        httpClient.responseBody = '';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(
              httpClient: httpClient,
              requestTimeout: const Duration(milliseconds: 50),
            );

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.networkError);
        expect(httpClient.requests.single.request.isAborted, isTrue);

        httpClient.pendingCompleter!.complete();
        repository.dispose();
      });

      // Billing-critical: endBroadcast controls when a paid slot is released.
      // A leaked connection here could leave a programme running (and billing)
      // indefinitely.
      test('aborts the request on timeout for endBroadcast as well', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.pendingCompleter = Completer<void>();
        httpClient.responseStatusCode = 200;
        httpClient.responseBody = '';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(
              httpClient: httpClient,
              requestTimeout: const Duration(milliseconds: 50),
            );

        final BroadcastControlResult result = await repository.endBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.networkError);
        expect(httpClient.requests.single.request.isAborted, isTrue);

        httpClient.pendingCompleter!.complete();
        repository.dispose();
      });

      test(
        'aborts the request on timeout for extendBroadcast as well',
        () async {
          final _FakeHttpClient httpClient = _FakeHttpClient();
          httpClient.pendingCompleter = Completer<void>();
          httpClient.responseStatusCode = 200;
          httpClient.responseBody = '';

          final BroadcastControlRepository repository =
              BroadcastControlRepository(
                httpClient: httpClient,
                requestTimeout: const Duration(milliseconds: 50),
              );

          final BroadcastControlResult result = await repository
              .extendBroadcast(
                programId: 'lv345678901',
                userSession: 'test_session',
                minutes: 30,
              );

          expect(result.success, isFalse);
          expect(result.errorCode, BroadcastControlErrorCode.networkError);
          expect(result.errorMessage, contains('TimeoutException'));
          expect(result.errorMessage, contains('0:00:00.050'));
          expect(httpClient.requests.single.request.isAborted, isTrue);

          httpClient.pendingCompleter!.complete();
          repository.dispose();
        },
      );

      test('does NOT abort the request for non-timeout failures', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 500;
        httpClient.responseBody = 'boom';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(
              httpClient: httpClient,
              requestTimeout: const Duration(milliseconds: 50),
            );

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(
          httpClient.requests.single.request.isAborted,
          isFalse,
          reason: 'abort() should only be called on timeout, not HTTP errors',
        );

        repository.dispose();
      });

      test('aborts the request when the response body stalls beyond timeout '
          '(Issue #466 follow-up)', () async {
        // Regression lock for the body-read timeout consistency fix:
        // [LiveCommentRepository._parseResponse] already wraps its
        // `response.transform(utf8.decoder).join()` with
        // `.timeout(_requestTimeout)`, but [BroadcastControlRepository]
        // was missing the same guard. A stalled body would otherwise
        // hang the broadcast Start/End/Extend call indefinitely even
        // though `request.close()` itself returned. With the fix in
        // place, the [TimeoutException] thrown from the body-read
        // propagates back to the catch block which aborts the
        // underlying request.
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.bodyStallCompleter = Completer<void>();
        httpClient.responseStatusCode = 200;
        httpClient.responseBody = '';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(
              httpClient: httpClient,
              requestTimeout: const Duration(milliseconds: 50),
            );

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, BroadcastControlErrorCode.networkError);
        expect(result.errorMessage, contains('TimeoutException'));
        // Mirror LiveCommentRepository's body-stall assertion pattern:
        // the configured duration (50ms) is preserved in the error
        // message via `_handleTimeout`'s `e.toString()` so incident
        // triage can see how long we waited. Using a partial match
        // tolerates both the ms (`0:00:00.050`) and microseconds
        // (`0:00:00.050000`) formatting variants.
        expect(result.errorMessage, contains('0:00:00.050'));
        expect(httpClient.requests.single.request.isAborted, isTrue);

        httpClient.bodyStallCompleter!.complete();
        repository.dispose();
      });
    });

    group('defensive input validation', () {
      test(
        'rejects user_session containing CR / LF / NUL (header injection)',
        () async {
          for (final String poison in <String>[
            'valid\r\nX-Injected: 1',
            'valid\nfoo',
            'valid\r',
            'bad\u0000byte',
          ]) {
            final _FakeHttpClient httpClient = _FakeHttpClient();
            final BroadcastControlRepository repository =
                BroadcastControlRepository(httpClient: httpClient);

            final String caseLabel =
                'poisoned session: '
                '${poison.codeUnits.map((int c) => '0x${c.toRadixString(16)}').toList()}';

            final BroadcastControlResult startResult = await repository
                .startBroadcast(programId: 'lv123', userSession: poison);
            expect(startResult.success, isFalse, reason: caseLabel);
            expect(
              startResult.errorCode,
              BroadcastControlErrorCode.malformedInput,
              reason: caseLabel,
            );

            final BroadcastControlResult endResult = await repository
                .endBroadcast(programId: 'lv123', userSession: poison);
            expect(endResult.success, isFalse, reason: caseLabel);
            expect(
              endResult.errorCode,
              BroadcastControlErrorCode.malformedInput,
              reason: caseLabel,
            );

            final BroadcastControlResult extendResult = await repository
                .extendBroadcast(
                  programId: 'lv123',
                  userSession: poison,
                  minutes: 30,
                );
            expect(extendResult.success, isFalse, reason: caseLabel);
            expect(
              extendResult.errorCode,
              BroadcastControlErrorCode.malformedInput,
              reason: caseLabel,
            );

            // No HTTP request should reach the fake client.
            expect(httpClient.requests, isEmpty, reason: caseLabel);

            repository.dispose();
          }
        },
      );

      test('rejects malformed programId values (path injection)', () async {
        for (final String malformed in <String>[
          'lv',
          'lv1a',
          'lv123/../admin',
          '123',
          'LV123',
          'lv 123',
          'lv-123',
          'lv123?foo=bar',
          'lv123#frag',
          'lv１２３',
        ]) {
          final _FakeHttpClient httpClient = _FakeHttpClient();
          final BroadcastControlRepository repository =
              BroadcastControlRepository(httpClient: httpClient);

          final String caseLabel = 'malformed lv: <$malformed>';

          final BroadcastControlResult startResult = await repository
              .startBroadcast(
                programId: malformed,
                userSession: 'valid_session',
              );
          expect(startResult.success, isFalse, reason: caseLabel);
          expect(
            startResult.errorCode,
            BroadcastControlErrorCode.malformedInput,
            reason: caseLabel,
          );

          final BroadcastControlResult endResult = await repository
              .endBroadcast(programId: malformed, userSession: 'valid_session');
          expect(endResult.success, isFalse, reason: caseLabel);
          expect(
            endResult.errorCode,
            BroadcastControlErrorCode.malformedInput,
            reason: caseLabel,
          );

          final BroadcastControlResult extendResult = await repository
              .extendBroadcast(
                programId: malformed,
                userSession: 'valid_session',
                minutes: 30,
              );
          expect(extendResult.success, isFalse, reason: caseLabel);
          expect(
            extendResult.errorCode,
            BroadcastControlErrorCode.malformedInput,
            reason: caseLabel,
          );

          expect(httpClient.requests, isEmpty, reason: caseLabel);

          repository.dispose();
        }
      });

      test('accepts normal well-formed programId', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 200;
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'session',
        );
        expect(result.success, isTrue);
        expect(httpClient.requests, hasLength(1));

        repository.dispose();
      });
    });

    group('response parsing', () {
      test('handles HTTP 204 as success', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 204;
        httpClient.responseBody = '';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isTrue);

        repository.dispose();
      });

      test(
        'startBroadcast and endBroadcast tell notSent from unknown',
        () async {
          for (final ({_FakeHttpClient client, BroadcastControlOutcome outcome})
              entry
              in <({_FakeHttpClient client, BroadcastControlOutcome outcome})>[
                (
                  client: _FakeHttpClient()..shouldThrowOnRequest = true,
                  outcome: BroadcastControlOutcome.notSent,
                ),
                (
                  client: _FakeHttpClient()..shouldThrowOnClose = true,
                  outcome: BroadcastControlOutcome.unknown,
                ),
              ]) {
            final BroadcastControlRepository repository =
                BroadcastControlRepository(httpClient: entry.client);
            addTearDown(repository.dispose);

            final BroadcastControlResult started = await repository
                .startBroadcast(
                  programId: 'lv345678901',
                  userSession: 'test_session',
                );
            final BroadcastControlResult ended = await repository.endBroadcast(
              programId: 'lv345678901',
              userSession: 'test_session',
            );

            expect(started.outcome, entry.outcome);
            expect(ended.outcome, entry.outcome);
          }
        },
      );

      test('handles non-JSON error body', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 500;
        httpClient.responseBody = 'Internal Server Error';

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.endBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorCode, 'HTTP_500');

        repository.dispose();
      });

      test('extracts error message from data.message', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseStatusCode = 400;
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 400},
          'data': <String, Object?>{'message': 'Invalid state transition'},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isFalse);
        expect(result.errorMessage, 'Invalid state transition');

        repository.dispose();
      });

      test('handles success response without data field', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        });

        final BroadcastControlRepository repository =
            BroadcastControlRepository(httpClient: httpClient);

        final BroadcastControlResult result = await repository.startBroadcast(
          programId: 'lv345678901',
          userSession: 'test_session',
        );

        expect(result.success, isTrue);
        expect(result.startTime, isNull);
        expect(result.endTime, isNull);

        repository.dispose();
      });
    });
  });

  group('BroadcastControlResult', () {
    test('isAlreadyEnded returns true for CONFLICT', () {
      const BroadcastControlResult result = BroadcastControlResult(
        success: false,
        errorCode: BroadcastControlErrorCode.conflict,
      );
      expect(result.isAlreadyEnded, isTrue);
    });

    test('a failure without an outcome counts as unknown', () {
      expect(
        const BroadcastControlResult(success: true).outcome,
        BroadcastControlOutcome.accepted,
      );
      expect(
        const BroadcastControlResult(
          success: false,
          errorCode: BroadcastControlErrorCode.forbidden,
        ).outcome,
        BroadcastControlOutcome.unknown,
      );
    });

    test('isAlreadyEnded returns false for other errors', () {
      const BroadcastControlResult result = BroadcastControlResult(
        success: false,
        errorCode: BroadcastControlErrorCode.forbidden,
      );
      expect(result.isAlreadyEnded, isFalse);
    });
  });

  group('BroadcastControlErrorCode', () {
    test(
      'exposes distinct wire values for invalidParams vs malformedInput',
      () {
        // Regression lock: these codes must stay distinct so the UI can map
        // them to different messages (`ログインが必要です` vs
        // `入力に使用できない文字が含まれています`).
        expect(
          BroadcastControlErrorCode.invalidParams,
          isNot(BroadcastControlErrorCode.malformedInput),
        );
        expect(BroadcastControlErrorCode.invalidParams, 'INVALID_PARAMS');
        expect(BroadcastControlErrorCode.malformedInput, 'MALFORMED_INPUT');
      },
    );
  });
}

/// Sends one extension to [httpClient] and returns the result.
Future<BroadcastControlResult> _extend(
  _FakeHttpClient httpClient, {
  String programId = 'lv345678901',
  String userSession = 'test_session',
  int minutes = 30,
}) async {
  final BroadcastControlRepository repository = BroadcastControlRepository(
    httpClient: httpClient,
    requestTimeout: const Duration(milliseconds: 50),
  );
  addTearDown(repository.dispose);
  return repository.extendBroadcast(
    programId: programId,
    userSession: userSession,
    minutes: minutes,
  );
}

class _CapturedRequest {
  _CapturedRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.request,
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final _FakeHttpClientRequest request;
  final String? body;
}

class _FakeHttpClient implements HttpClient {
  String responseBody = '';
  int responseStatusCode = 200;
  bool shouldThrowOnRequest = false;

  /// When true, the connection breaks after the request was written.
  bool shouldThrowOnClose = false;
  final List<_CapturedRequest> requests = <_CapturedRequest>[];

  /// When set, each request's `close()` awaits this completer before
  /// returning a response — used to simulate a stalled server for timeout
  /// coverage.
  Completer<void>? pendingCompleter;

  /// When set, the response body stream awaits this completer before
  /// emitting data — used to simulate a server that returns headers
  /// quickly but stalls while streaming the body. Drives the body-read
  /// `_requestTimeout` regression test added by Issue #466 sage review.
  Completer<void>? bodyStallCompleter;

  @override
  Future<HttpClientRequest> putUrl(Uri url) async {
    if (shouldThrowOnRequest) {
      throw const SocketException('Simulated network error');
    }
    return _FakeHttpClientRequest(uri: url, client: this, method: 'PUT');
  }

  @override
  Future<HttpClientRequest> postUrl(Uri url) async {
    if (shouldThrowOnRequest) {
      throw const SocketException('Simulated network error');
    }
    return _FakeHttpClientRequest(uri: url, client: this, method: 'POST');
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (shouldThrowOnRequest) {
      throw const SocketException('Simulated network error');
    }
    return _FakeHttpClientRequest(uri: url, client: this, method: 'GET');
  }

  @override
  set connectionTimeout(Duration? timeout) {}

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class _FakeHttpClientRequest implements HttpClientRequest {
  _FakeHttpClientRequest({
    required this.uri,
    required this.client,
    required this.method,
  });

  @override
  final Uri uri;
  final _FakeHttpClient client;
  @override
  final String method;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();
  final StringBuffer _body = StringBuffer();

  bool isAborted = false;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    isAborted = true;
  }

  @override
  HttpHeaders get headers => _headers;

  @override
  void write(Object? obj) {
    _body.write(obj);
  }

  @override
  Future<HttpClientResponse> close() async {
    final Map<String, String> headerMap = <String, String>{};
    _headers._values.forEach((String key, List<String> values) {
      if (values.isNotEmpty) {
        headerMap[key] = values.first;
      }
    });

    client.requests.add(
      _CapturedRequest(
        method: method,
        uri: uri,
        headers: headerMap,
        request: this,
        body: _body.isNotEmpty ? _body.toString() : null,
      ),
    );

    if (client.shouldThrowOnClose) {
      throw const HttpException('Simulated disconnect');
    }

    final Completer<void>? gate = client.pendingCompleter;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }

    return _FakeHttpClientResponse(
      statusCode: client.responseStatusCode,
      body: client.responseBody,
      bodyStallCompleter: client.bodyStallCompleter,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name] = <String>[value.toString()];
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _values.putIfAbsent(name, () => <String>[]).add(value.toString());
  }

  @override
  List<String>? operator [](String name) {
    return _values[name];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class _FakeHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeHttpClientResponse({
    required this.statusCode,
    required String body,
    this.bodyStallCompleter,
  }) : _body = body;

  @override
  final int statusCode;
  final String _body;

  /// When set, the response body stream awaits this completer before
  /// emitting data — used to simulate a stalled response body for
  /// body-read timeout coverage. Mirrors the same hook already in
  /// place on [LiveCommentRepository]'s test fake.
  final Completer<void>? bodyStallCompleter;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final Completer<void>? stall = bodyStallCompleter;
    if (stall != null && !stall.isCompleted) {
      final Stream<List<int>> delayed = stall.future
          .then<List<int>>((_) => utf8.encode(_body))
          .asStream();
      return delayed.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
    }
    return Stream<List<int>>.value(utf8.encode(_body)).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<E> drain<E>([E? futureValue]) {
    return listen(null).asFuture<E>(futureValue as E);
  }

  @override
  Future<Socket> detachSocket() {
    throw UnimplementedError();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}
