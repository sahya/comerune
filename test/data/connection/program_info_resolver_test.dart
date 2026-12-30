import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comerune/data/connection/program_info_resolver.dart';
import 'package:comerune/data/connection/watch_page_web_socket_url_resolver.dart';
import 'package:comerune/domain/connection/connection_clients.dart';
import 'package:comerune/domain/models/follow_program.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ProgramInfoResolver', () {
    test('resolves NDGR viewUri from programinfo API', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'status': 'onAir',
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/BBzh6D87sTyy',
            },
          ],
          'title': 'Test Program',
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv350186414',
        userSession: 'user_session_abc123',
      );

      expect(
        result.viewUri.toString(),
        'https://mpn.live.nicovideo.jp/api/view/v4/BBzh6D87sTyy',
      );
      expect(result.title, 'Test Program');
      expect(result.supplierUserId, isNull);
      expect(result.broadcasterName, isNull);
      expect(result.beginAt, isNull);
      expect(result.programStatus, ProgramStatus.onAir);
      expect(result.isTimeshift, isFalse);

      expect(httpClient.requests, hasLength(1));
      final _CapturedRequest request = httpClient.requests[0];
      expect(
        request.uri.toString(),
        'https://live2.nicovideo.jp/watch/lv350186414/programinfo',
      );
      expect(request.headers['X-Niconico-Session'], 'user_session_abc123');
      expect(request.headers['User-Agent'], isNotNull);

      resolver.dispose();
    });

    test(
      'extracts programStatus=ended for timeshift programs (#639 cause 2)',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'status': 'ended',
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri':
                    'https://mpn.live.nicovideo.jp/api/view/v4/TimeshiftXYZ',
              },
            ],
            'title': 'Past Program',
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );
        final ProgramInfo result = await resolver.resolve(
          lv: 'lv999',
          userSession: 'session',
        );

        expect(result.programStatus, ProgramStatus.ended);
        expect(result.isTimeshift, isTrue);
        expect(
          result.viewUri.toString(),
          'https://mpn.live.nicovideo.jp/api/view/v4/TimeshiftXYZ',
        );
        resolver.dispose();
      },
    );

    test('returns ended status and metadata with null viewUri when an ended '
        'program has rooms=[] (#654)', () async {
      // Shape reported on a real device in #654: an ended broadcast
      // returns title and status but an empty `rooms` list.
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'status': 'ended',
          'rooms': <Object?>[],
          'title': 'Ended Program',
          'beginAt': '2025-07-01T12:00:00+09:00',
          'broadcaster': <String, Object?>{'id': '12345', 'name': '配信者E'},
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );
      final ProgramInfo result = await resolver.resolve(
        lv: 'lv350354888',
        userSession: 'session',
      );

      expect(result.viewUri, isNull);
      expect(result.programStatus, ProgramStatus.ended);
      expect(result.isTimeshift, isTrue);
      expect(result.title, 'Ended Program');
      expect(result.beginAt!.toUtc(), DateTime.utc(2025, 7, 1, 3, 0, 0));
      expect(result.supplierUserId, '12345');
      expect(result.broadcasterName, '配信者E');
      resolver.dispose();
    });

    // Issue #654: every shape in which `rooms[0].viewUri` cannot be
    // extracted. Ended programs must still resolve (viewUri=null, treated
    // as timeshift); live programs must keep throwing with the title so
    // the caller falls back to the WebSocket handshake. Each shape gets
    // its own test so one failure does not hide the others.
    final Map<String, Map<String, Object?>> unusableRoomsVariants =
        <String, Map<String, Object?>>{
          'rooms key missing': <String, Object?>{},
          'room without viewUri': <String, Object?>{
            'rooms': <Object?>[<String, Object?>{}],
          },
          'room not a JSON object': <String, Object?>{
            'rooms': <Object?>['unexpected'],
          },
          'empty viewUri': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{'viewUri': ''},
            ],
          },
          'non-string viewUri': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{'viewUri': 42},
            ],
          },
          // `Uri.tryParse` returns null for this (unterminated IPv6 host).
          'unparseable viewUri': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{'viewUri': 'http://[::1'},
            ],
          },
        };

    for (final MapEntry<String, Map<String, Object?>> variant
        in unusableRoomsVariants.entries) {
      test('returns null viewUri for an ended program when '
          '${variant.key} (#654)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'status': 'ended',
            'title': 'Ended Program',
            ...variant.value,
          },
        });
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv999',
          userSession: 'session',
        );

        expect(result.viewUri, isNull);
        expect(result.isTimeshift, isTrue);
        expect(result.title, 'Ended Program');
        resolver.dispose();
      });

      test('still throws with the title for an onAir program when '
          '${variant.key} (#654)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'status': 'onAir',
            'title': 'Live Program',
            ...variant.value,
          },
        });
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        await expectLater(
          resolver.resolve(lv: 'lv999', userSession: 'session'),
          throwsA(
            isA<ProgramInfoResolveException>().having(
              (ProgramInfoResolveException e) => e.title,
              'title',
              'Live Program',
            ),
          ),
        );
        resolver.dispose();
      });
    }

    test('ProgramInfo asserts that viewUri is only null for ended '
        'programs (#654)', () {
      expect(() => ProgramInfo(), throwsA(isA<AssertionError>()));
      expect(
        () => ProgramInfo(programStatus: ProgramStatus.onAir),
        throwsA(isA<AssertionError>()),
      );
      expect(
        const ProgramInfo(programStatus: ProgramStatus.ended).viewUri,
        isNull,
      );
    });

    test('throws with the title when status is not a string, even if rooms '
        'is empty (#654)', () async {
      // `status` is parsed before `rooms`; a malformed status must still
      // surface the title so the caller can show it before the WebSocket
      // fallback.
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'status': 42,
          'title': 'Malformed Status',
          'rooms': <Object?>[],
        },
      });
      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      await expectLater(
        resolver.resolve(lv: 'lv999', userSession: 'session'),
        throwsA(
          isA<ProgramInfoResolveException>().having(
            (ProgramInfoResolveException e) => e.title,
            'title',
            'Malformed Status',
          ),
        ),
      );
      resolver.dispose();
    });

    test(
      'programStatus is null when status field is missing or unknown',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            // No 'status' field.
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/Unknown',
              },
            ],
            'title': 'Unknown Status Program',
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );
        final ProgramInfo result = await resolver.resolve(
          lv: 'lv000',
          userSession: 'session',
        );

        expect(result.programStatus, isNull);
        expect(
          result.isTimeshift,
          isFalse,
          reason:
              'unknown status must be treated as "assume live" so callers '
              'preserve historical behaviour (Issue #639 follow-up).',
        );
        resolver.dispose();
      },
    );

    test('extracts broadcaster user ID from broadcaster array', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Broadcaster Program',
          'broadcaster': <Object?>[
            <String, Object?>{'id': 67890, 'name': '配信者A'},
          ],
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/Broadcaster',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv1000',
        userSession: 'session',
      );

      expect(result.title, 'Broadcaster Program');
      expect(result.supplierUserId, '67890');
      expect(result.broadcasterName, '配信者A');

      resolver.dispose();
    });

    test('extracts broadcaster user ID from broadcaster object '
        '(current niconive user-live shape)', () async {
      // Real-world payload shape observed at:
      //   GET https://live2.nicovideo.jp/watch/<lv>/programinfo
      // for niconive user-live broadcasts. `data.broadcaster` is a
      // single object, not an array, and `id` is a string.
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'User Live Program',
          'broadcaster': <String, Object?>{'id': '11111111', 'name': 'テスト配信者A'},
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/UserLive',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2000',
        userSession: 'session',
      );

      expect(result.title, 'User Live Program');
      expect(result.supplierUserId, '11111111');
      expect(result.broadcasterName, 'テスト配信者A');

      resolver.dispose();
    });

    test('extracts broadcaster user ID from object with int id '
        '(type tolerance)', () async {
      // Same shape as the user-live response, but `id` is an int rather
      // than a string. The extractor should normalise via toString().
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Int Id Object',
          'broadcaster': <String, Object?>{'id': 12345678, 'name': '配信者X'},
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/IntId',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2100',
        userSession: 'session',
      );

      expect(result.supplierUserId, '12345678');
      expect(result.broadcasterName, '配信者X');

      resolver.dispose();
    });

    test('falls back to supplier when broadcaster object is empty', () async {
      // broadcaster is an empty object — neither id nor name available.
      // supplier should be consulted as fallback.
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Empty Broadcaster Object',
          'broadcaster': <String, Object?>{},
          'supplier': <String, Object?>{
            'name': 'サプライヤー',
            'programProviderId': 99999,
          },
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/EmptyB',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2200',
        userSession: 'session',
      );

      expect(result.supplierUserId, '99999');
      expect(result.broadcasterName, 'サプライヤー');

      resolver.dispose();
    });

    test(
      'returns null broadcaster info when broadcaster is an empty array',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'Empty Array',
            'broadcaster': <Object?>[],
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/EmptyArr',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv2300',
          userSession: 'session',
        );

        expect(result.supplierUserId, isNull);
        expect(result.broadcasterName, isNull);

        resolver.dispose();
      },
    );

    test(
      'prefers broadcaster object over supplier when both present',
      () async {
        // When `broadcaster` is provided as an object with both id and
        // name, the supplier section must not override either.
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'Object Wins',
            'broadcaster': <String, Object?>{'id': '11111', 'name': '本来の配信者'},
            'supplier': <String, Object?>{
              'name': '違う名前',
              'programProviderId': 22222,
            },
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri':
                    'https://mpn.live.nicovideo.jp/api/view/v4/ObjectWins',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv2400',
          userSession: 'session',
        );

        expect(result.supplierUserId, '11111');
        expect(result.broadcasterName, '本来の配信者');

        resolver.dispose();
      },
    );

    test(
      'falls back to supplier name and ID when broadcaster is absent',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'Supplier Fallback',
            'supplier': <String, Object?>{
              'name': 'テスト配信者',
              'programProviderId': 12345,
            },
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri':
                    'https://mpn.live.nicovideo.jp/api/view/v4/TestSupplier',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv999',
          userSession: 'session',
        );

        expect(result.title, 'Supplier Fallback');
        expect(result.supplierUserId, '12345');
        expect(result.broadcasterName, 'テスト配信者');

        resolver.dispose();
      },
    );

    test('prefers broadcaster over supplier when both exist', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Both Present',
          'broadcaster': <Object?>[
            <String, Object?>{'id': 11111, 'name': '配信者B'},
          ],
          'supplier': <String, Object?>{'programProviderId': 22222},
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/BothPresent',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv1001',
        userSession: 'session',
      );

      expect(result.supplierUserId, '11111');
      expect(result.broadcasterName, '配信者B');

      resolver.dispose();
    });

    test(
      'returns null supplierUserId when neither broadcaster nor supplier has ID',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'No IDs',
            'broadcaster': <Object?>[
              <String, Object?>{'name': '名前だけ'},
            ],
            'supplier': <String, Object?>{'name': 'テスト配信者'},
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/NoIds',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv888',
          userSession: 'session',
        );

        expect(result.title, 'No IDs');
        expect(result.supplierUserId, isNull);
        // broadcaster[0].name is preferred over supplier.name even without id.
        expect(result.broadcasterName, '名前だけ');

        resolver.dispose();
      },
    );

    test(
      'extracts broadcaster name when id is absent and no supplier exists',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'Name Only Broadcaster',
            'broadcaster': <Object?>[
              <String, Object?>{'name': '配信者のみ'},
            ],
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/NameOnly',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv777',
          userSession: 'session',
        );

        expect(result.title, 'Name Only Broadcaster');
        expect(result.supplierUserId, isNull);
        expect(result.broadcasterName, '配信者のみ');

        resolver.dispose();
      },
    );

    test('uses supplier userId when broadcaster has name but no id', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Mixed Sources',
          'broadcaster': <Object?>[
            <String, Object?>{'name': '配信者C'},
          ],
          'supplier': <String, Object?>{
            'programProviderId': 99999,
            'name': 'サプライヤー名',
          },
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/MixedSrc',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv776',
        userSession: 'session',
      );

      // broadcaster name preferred, supplier userId used as fallback.
      expect(result.broadcasterName, '配信者C');
      expect(result.supplierUserId, '99999');

      resolver.dispose();
    });

    test('uses supplier name when broadcaster has id but no name', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Id Only Broadcaster',
          'broadcaster': <Object?>[
            <String, Object?>{'id': 55555},
          ],
          'supplier': <String, Object?>{'name': 'サプライヤー補完名'},
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/IdOnly',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv775',
        userSession: 'session',
      );

      // broadcaster id used, supplier name used as fallback.
      expect(result.supplierUserId, '55555');
      expect(result.broadcasterName, 'サプライヤー補完名');

      resolver.dispose();
    });

    test('extracts beginAt from ISO 8601 string', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'BeginAt Program',
          'beginAt': '2025-07-01T12:00:00+09:00',
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/BeginAtTest',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2000',
        userSession: 'session',
      );

      expect(result.beginAt, isNotNull);
      expect(result.beginAt, isA<DateTime>());
      // 2025-07-01T12:00:00+09:00 == 2025-07-01T03:00:00Z
      expect(result.beginAt!.toUtc(), DateTime.utc(2025, 7, 1, 3, 0, 0));

      resolver.dispose();
    });

    test('returns null beginAt when field is absent', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'No BeginAt',
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/NoBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2001',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('extracts beginAt from integer (seconds since epoch)', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      // 1719828000 == 2024-07-01T10:00:00Z
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'BeginAt Integer',
          'beginAt': 1719828000,
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/BeginAtInt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2002',
        userSession: 'session',
      );

      expect(result.beginAt, isNotNull);
      expect(result.beginAt!.toUtc(), DateTime.utc(2024, 7, 1, 10, 0, 0));

      resolver.dispose();
    });

    test('returns null beginAt for empty string', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Empty BeginAt',
          'beginAt': '',
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/EmptyBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2003',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('returns null beginAt for invalid date string', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Invalid BeginAt',
          'beginAt': 'not-a-date',
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/InvalidBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2004',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('returns null beginAt when value is explicit null', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Null BeginAt',
          'beginAt': null,
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/NullBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2005',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('returns null beginAt for unexpected type (bool)', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Bool BeginAt',
          'beginAt': true,
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/BoolBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2006',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('returns null beginAt for float value', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
        'data': <String, Object?>{
          'title': 'Float BeginAt',
          'beginAt': 1719828000.5,
          'rooms': <Object?>[
            <String, Object?>{
              'viewUri':
                  'https://mpn.live.nicovideo.jp/api/view/v4/FloatBeginAt',
            },
          ],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      final ProgramInfo result = await resolver.resolve(
        lv: 'lv2007',
        userSession: 'session',
      );

      expect(result.beginAt, isNull);

      resolver.dispose();
    });

    test('extracts the end time and the server clock', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient()
        ..responseDate = DateTime.utc(2024, 7, 1, 10, 25)
        ..responseBody = _onAirBodyWithEndAt(1719829800);
      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );
      addTearDown(resolver.dispose);

      final ProgramInfo result = await resolver.resolve(lv: 'lv100');

      expect(result.endAt, DateTime.utc(2024, 7, 1, 10, 30));
      expect(result.serverTime, DateTime.utc(2024, 7, 1, 10, 25));
    });

    test('resolves without the end time and the server clock', () async {
      for (final Object? endAt in <Object?>[
        null,
        '',
        'soon',
        1719829800.5,
        true,
        <Object?>[],
        9000000000000000000,
      ]) {
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: _FakeHttpClient()
            ..responseBody = _onAirBodyWithEndAt(endAt),
        );
        addTearDown(resolver.dispose);

        final ProgramInfo result = await resolver.resolve(lv: 'lv100');

        expect(result.endAt, isNull, reason: 'endAt: $endAt');
        expect(result.serverTime, isNull, reason: 'endAt: $endAt');
        expect(result.viewUri, isNotNull, reason: 'endAt: $endAt');
      }
    });

    group('vposBaseAt (Issue #465)', () {
      test('extracts vposBaseAt from programSchedule.vposBaseTime '
          '(seconds epoch)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'vpos test',
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V1',
              },
            ],
            'programSchedule': <String, Object?>{
              'vposBaseTime': 1719828060, // 2024-07-01 10:01:00Z
            },
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv100',
          userSession: 'session',
        );

        expect(result.vposBaseAt, isNotNull);
        expect(result.vposBaseAt!.toUtc(), DateTime.utc(2024, 7, 1, 10, 1, 0));

        resolver.dispose();
      });

      test('extracts vposBaseAt from programSchedule.vposBaseTime '
          '(ISO 8601 string)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V2',
              },
            ],
            'programSchedule': <String, Object?>{
              'vposBaseTime': '2025-07-01T12:00:00+09:00',
            },
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv101',
          userSession: 'session',
        );

        expect(result.vposBaseAt, isNotNull);
        expect(result.vposBaseAt!.toUtc(), DateTime.utc(2025, 7, 1, 3, 0, 0));

        resolver.dispose();
      });

      test('extracts vposBaseAt from programSchedule.vposBaseTime '
          '(milliseconds epoch)', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        // 1719828060000 == 2024-07-01T10:01:00Z (milliseconds since epoch).
        // Locks the 13+-digit branch of parseDateTimeFlexible against
        // regressions where the threshold is moved or removed.
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V1ms',
              },
            ],
            'programSchedule': <String, Object?>{'vposBaseTime': 1719828060000},
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv100ms',
          userSession: 'session',
        );

        expect(result.vposBaseAt, isNotNull);
        expect(result.vposBaseAt!.toUtc(), DateTime.utc(2024, 7, 1, 10, 1, 0));

        resolver.dispose();
      });

      test('falls back to top-level data.vposBaseAt when programSchedule '
          'is absent', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V3',
              },
            ],
            'vposBaseAt': 1719828120, // 2024-07-01 10:02:00Z
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv102',
          userSession: 'session',
        );

        expect(result.vposBaseAt, isNotNull);
        expect(result.vposBaseAt!.toUtc(), DateTime.utc(2024, 7, 1, 10, 2, 0));

        resolver.dispose();
      });

      test('vposBaseAt is null when neither programSchedule nor top-level '
          'field is present — beginAt fallback preserved', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V4',
              },
            ],
            'beginAt': 1719828000,
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv103',
          userSession: 'session',
        );

        expect(
          result.vposBaseAt,
          isNull,
          reason:
              'no vpos base field is present; caller falls back to '
              'beginAt via computeVpos()',
        );
        expect(result.beginAt, isNotNull);

        resolver.dispose();
      });

      test('invalid vposBaseTime shapes (float / bool / empty string) are '
          'rejected and vposBaseAt stays null', () async {
        // Three shapes that would yield a garbage DateTime if accepted
        // uncritically. Run them sequentially against the same resolver
        // instance (distinct responses) to lock the strict parsing.
        const List<Object?> badShapes = <Object?>[
          1719828000.5, // float
          true, // bool
          '', // empty string
          'not-a-date', // unparseable string
          <String>[], // list
          <String, Object?>{}, // nested map
        ];

        for (final Object? bad in badShapes) {
          final _FakeHttpClient httpClient = _FakeHttpClient();
          httpClient.responseBody = jsonEncode(<String, Object?>{
            'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
            'data': <String, Object?>{
              'rooms': <Object?>[
                <String, Object?>{
                  'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V5',
                },
              ],
              'programSchedule': <String, Object?>{'vposBaseTime': bad},
            },
          });

          final ProgramInfoResolver resolver = ProgramInfoResolver(
            httpClient: httpClient,
          );

          final ProgramInfo result = await resolver.resolve(
            lv: 'lv104',
            userSession: 'session',
          );

          expect(
            result.vposBaseAt,
            isNull,
            reason:
                'bad shape ${bad.runtimeType} ($bad) must be rejected so '
                'comment vpos stays on the safe beginAt fallback rather '
                'than decoding garbage timestamps.',
          );

          resolver.dispose();
        }
      });

      test('programSchedule.vposBaseTime takes precedence over the '
          'top-level vposBaseAt fallback when both are present', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/V6',
              },
            ],
            // Primary path: programSchedule.vposBaseTime → 10:03:00Z.
            'programSchedule': <String, Object?>{'vposBaseTime': 1719828180},
            // Fallback path: data.vposBaseAt → 10:04:00Z. Must be
            // ignored because the primary path is populated.
            'vposBaseAt': 1719828240,
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(
          lv: 'lv105',
          userSession: 'session',
        );

        expect(result.vposBaseAt!.toUtc(), DateTime.utc(2024, 7, 1, 10, 3, 0));

        resolver.dispose();
      });
    });

    test(
      'sends request without auth headers when user_session is empty',
      () async {
        final _FakeHttpClient httpClient = _FakeHttpClient();
        httpClient.responseBody = jsonEncode(<String, Object?>{
          'meta': <String, Object?>{'status': 200, 'errorCode': 'OK'},
          'data': <String, Object?>{
            'title': 'Public Program',
            'rooms': <Object?>[
              <String, Object?>{
                'viewUri':
                    'https://mpn.live.nicovideo.jp/api/view/v4/PublicTest',
              },
            ],
          },
        });

        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        final ProgramInfo result = await resolver.resolve(lv: 'lv123');
        expect(result.title, 'Public Program');

        expect(httpClient.requests, hasLength(1));
        final _CapturedRequest request = httpClient.requests[0];
        // No auth headers should be set.
        expect(request.headers['Cookie'], isNull);
        expect(request.headers['X-Niconico-Session'], isNull);
        expect(request.headers['User-Agent'], isNotNull);

        resolver.dispose();
      },
    );

    test('throws when API returns non-200', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseStatusCode = 401;
      httpClient.responseBody = 'Unauthorized';

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      await expectLater(
        resolver.resolve(lv: 'lv123', userSession: 'session'),
        throwsA(isA<ProgramInfoResolveException>()),
      );

      resolver.dispose();
    });

    group('programinfo 404, 400 or 401 and the watch page (#1069, #1064)', () {
      final Uri wsUrl = Uri.parse('wss://a.live2.nicovideo.jp/wsapi/v2/x');

      _ResolverWithLookups build({
        required int status,
        String body = '',
        Future<WatchPageWebSocketUrlResult> Function()? page,
        bool withLookup = true,
      }) {
        final _FakeHttpClient httpClient = _FakeHttpClient()
          ..responseStatusCode = status
          ..responseBody = body;
        final List<String> lookups = <String>[];
        final ProgramInfoWatchPageLookup? lookup = withLookup
            ? ({required String lv, required String userSession}) {
                lookups.add('$lv/$userSession');
                return page?.call() ??
                    Future<WatchPageWebSocketUrlResult>.value(
                      const WatchPageWebSocketUrlResult.unavailable(),
                    );
              }
            : null;
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );
        return (
          resolver: resolver,
          resolve: () => resolver.resolve(
            lv: 'lv123',
            userSession: 'session',
            watchPageLookup: lookup,
          ),
          lookups: lookups,
        );
      }

      Matcher failure({
        required int? statusCode,
        bool notFound = false,
        bool loginRequired = false,
      }) {
        return throwsA(
          isA<ProgramInfoResolveException>()
              .having(
                (ProgramInfoResolveException e) => e.statusCode,
                'statusCode',
                statusCode,
              )
              .having(
                (ProgramInfoResolveException e) => e.programNotFound,
                'programNotFound',
                notFound,
              )
              .having(
                (ProgramInfoResolveException e) =>
                    e.loginRequiredForEndedProgram,
                'loginRequiredForEndedProgram',
                loginRequired,
              ),
        );
      }

      test('returns an ended program without a view URI when the watch page '
          'says it ended', () async {
        final _ResolverWithLookups built = build(
          status: 404,
          page: () async => WatchPageWebSocketUrlResult.resolved(
            wsUrl,
            programEnded: true,
            programTitle: 'Page Title',
            broadcasterName: 'Page Broadcaster',
          ),
        );

        final ProgramInfo info = await built.resolve();

        expect(info.isTimeshift, isTrue);
        expect(info.viewUri, isNull);
        expect(info.title, 'Page Title');
        expect(info.broadcasterName, 'Page Broadcaster');
        expect(built.lookups, <String>['lv123/session']);
        built.resolver.dispose();
      });

      test('returns an ended program when the watch page says it ended but '
          'the user cannot watch it, so the timeshift notice can say '
          'why', () async {
        final _ResolverWithLookups built = build(
          status: 404,
          page: () async => const WatchPageWebSocketUrlResult.notWatchable(
            programEnded: true,
          ),
        );

        final ProgramInfo info = await built.resolve();

        expect(info.isTimeshift, isTrue);
        built.resolver.dispose();
      });

      test(
        'reports a missing program when the watch page is 404 too',
        () async {
          final _ResolverWithLookups built = build(
            status: 404,
            page: () async => const WatchPageWebSocketUrlResult.notFound(),
          );

          await expectLater(
            built.resolve(),
            failure(statusCode: 404, notFound: true),
          );
          built.resolver.dispose();
        },
      );

      test('reports a missing program when programinfo refuses the ID with '
          '400 and the watch page is 404', () async {
        final _ResolverWithLookups built = build(
          status: 400,
          page: () async => const WatchPageWebSocketUrlResult.notFound(),
        );

        await expectLater(
          built.resolve(),
          failure(statusCode: 400, notFound: true),
        );
        built.resolver.dispose();
      });

      test('keeps the plain 400 failure when the watch page does not say the '
          'program is missing', () async {
        final _ResolverWithLookups built = build(
          status: 400,
          page: () async => WatchPageWebSocketUrlResult.resolved(wsUrl),
        );

        await expectLater(built.resolve(), failure(statusCode: 400));
        expect(built.lookups, hasLength(1));
        built.resolver.dispose();
      });

      final Map<String, Future<WatchPageWebSocketUrlResult> Function()>
      keepsPlain404 = <String, Future<WatchPageWebSocketUrlResult> Function()>{
        'the watch page does not say it ended': () async =>
            WatchPageWebSocketUrlResult.resolved(wsUrl),
        'the watch page could not be read': () async =>
            const WatchPageWebSocketUrlResult.unavailable(),
        'the lookup throws': () async => throw StateError('lookup failed'),
      };
      for (final MapEntry<
            String,
            Future<WatchPageWebSocketUrlResult> Function()
          >
          entry
          in keepsPlain404.entries) {
        test('keeps the plain 404 failure when ${entry.key}', () async {
          final _ResolverWithLookups built = build(
            status: 404,
            page: entry.value,
          );

          await expectLater(built.resolve(), failure(statusCode: 404));
          expect(built.lookups, hasLength(1));
          built.resolver.dispose();
        });
      }

      test('keeps the plain 404 failure without a watch page lookup', () async {
        final _ResolverWithLookups built = build(
          status: 404,
          withLookup: false,
        );

        await expectLater(built.resolve(), failure(statusCode: 404));
        built.resolver.dispose();
      });

      final Map<String, Future<WatchPageWebSocketUrlResult> Function()>
      endedPages = <String, Future<WatchPageWebSocketUrlResult> Function()>{
        'can be watched': () async => WatchPageWebSocketUrlResult.resolved(
          wsUrl,
          programEnded: true,
          programTitle: 'Page Title',
          broadcasterName: 'Page Broadcaster',
        ),
        'cannot be watched': () async =>
            const WatchPageWebSocketUrlResult.notWatchable(
              programEnded: true,
              programTitle: 'Page Title',
              broadcasterName: 'Page Broadcaster',
            ),
      };
      for (final MapEntry<
            String,
            Future<WatchPageWebSocketUrlResult> Function()
          >
          entry
          in endedPages.entries) {
        test('asks for login on HTTP 401 when the watch page says the program '
            'ended and ${entry.key}', () async {
          final _ResolverWithLookups built = build(
            status: 401,
            body: 'secret-body',
            page: entry.value,
          );

          await expectLater(
            built.resolve(),
            failure(statusCode: 401, loginRequired: true),
          );
          await expectLater(
            built.resolve(),
            throwsA(
              isA<ProgramInfoResolveException>()
                  .having(
                    (ProgramInfoResolveException e) => e.toString(),
                    'toString',
                    isNot(contains('secret-body')),
                  )
                  .having(
                    (ProgramInfoResolveException e) => e.title,
                    'title',
                    'Page Title',
                  )
                  .having(
                    (ProgramInfoResolveException e) => e.broadcasterName,
                    'broadcasterName',
                    'Page Broadcaster',
                  ),
            ),
          );
          expect(built.lookups.first, 'lv123/session');
          built.resolver.dispose();
        });
      }

      final Map<String, Future<WatchPageWebSocketUrlResult> Function()>
      keepsPlain401 = <String, Future<WatchPageWebSocketUrlResult> Function()>{
        'the watch page does not say it ended': () async =>
            WatchPageWebSocketUrlResult.resolved(wsUrl),
        'the watch page could not be read': () async =>
            const WatchPageWebSocketUrlResult.unavailable(),
        'the watch page is 404': () async =>
            const WatchPageWebSocketUrlResult.notFound(),
        'the lookup throws': () async => throw StateError('lookup failed'),
      };
      for (final MapEntry<
            String,
            Future<WatchPageWebSocketUrlResult> Function()
          >
          entry
          in keepsPlain401.entries) {
        test('keeps the plain 401 failure when ${entry.key}', () async {
          final _ResolverWithLookups built = build(
            status: 401,
            page: entry.value,
          );

          await expectLater(built.resolve(), failure(statusCode: 401));
          expect(built.lookups, hasLength(1));
          built.resolver.dispose();
        });
      }

      final Map<String, (Future<WatchPageWebSocketUrlResult> Function(), bool)>
      rememberedAfter401 =
          <String, (Future<WatchPageWebSocketUrlResult> Function(), bool)>{
            'does not say it ended': (
              () async => WatchPageWebSocketUrlResult.resolved(wsUrl),
              true,
            ),
            'cannot be watched and does not say it ended': (
              () async => const WatchPageWebSocketUrlResult.notWatchable(),
              true,
            ),
            'is 404': (
              () async => const WatchPageWebSocketUrlResult.notFound(),
              true,
            ),
            'could not be read': (
              () async => const WatchPageWebSocketUrlResult.unavailable(),
              false,
            ),
            'says it ended': (
              () async => WatchPageWebSocketUrlResult.resolved(
                wsUrl,
                programEnded: true,
              ),
              false,
            ),
          };
      for (final MapEntry<
            String,
            (Future<WatchPageWebSocketUrlResult> Function(), bool)
          >
          entry
          in rememberedAfter401.entries) {
        final bool remembered = entry.value.$2;
        test('${remembered ? 'skips' : 'reads'} the watch page on the next '
            '401 for the same program when it ${entry.key}', () async {
          final _ResolverWithLookups built = build(
            status: 401,
            page: entry.value.$1,
          );

          await expectLater(
            built.resolve(),
            throwsA(isA<ProgramInfoResolveException>()),
          );
          await expectLater(
            built.resolve(),
            throwsA(isA<ProgramInfoResolveException>()),
          );

          expect(built.lookups, hasLength(remembered ? 1 : 2));
          built.resolver.dispose();
        });
      }

      test('reads the watch page again after forgetWatchPageChecks, so a '
          'program that ended meanwhile asks for login', () async {
        bool ended = false;
        final _ResolverWithLookups built = build(
          status: 401,
          page: () async =>
              WatchPageWebSocketUrlResult.resolved(wsUrl, programEnded: ended),
        );

        await expectLater(built.resolve(), failure(statusCode: 401));
        ended = true;
        await expectLater(built.resolve(), failure(statusCode: 401));
        built.resolver.forgetWatchPageChecks();
        await expectLater(
          built.resolve(),
          failure(statusCode: 401, loginRequired: true),
        );

        expect(built.lookups, hasLength(2));
        built.resolver.dispose();
      });

      test('keeps the plain 401 failure without a watch page lookup', () async {
        final _ResolverWithLookups built = build(
          status: 401,
          withLookup: false,
        );

        await expectLater(built.resolve(), failure(statusCode: 401));
        built.resolver.dispose();
      });

      for (final int status in <int>[403, 500]) {
        test('does not read the watch page for HTTP $status, and leaves the '
            'response body out of the message', () async {
          final _ResolverWithLookups built = build(
            status: status,
            body: 'secret-body',
          );

          await expectLater(
            built.resolve(),
            throwsA(
              isA<ProgramInfoResolveException>()
                  .having(
                    (ProgramInfoResolveException e) => e.statusCode,
                    'statusCode',
                    status,
                  )
                  .having(
                    (ProgramInfoResolveException e) => e.toString(),
                    'toString',
                    isNot(contains('secret-body')),
                  ),
            ),
          );
          expect(built.lookups, isEmpty);
          built.resolver.dispose();
        });
      }

      test('does not read the watch page for HTTP 200', () async {
        final _ResolverWithLookups built = build(
          status: 200,
          body: jsonEncode(<String, Object?>{
            'data': <String, Object?>{
              'status': 'onAir',
              'rooms': <Object?>[
                <String, Object?>{'viewUri': 'https://example.com/view'},
              ],
            },
          }),
        );

        final ProgramInfo info = await built.resolve();

        expect(info.isTimeshift, isFalse);
        expect(built.lookups, isEmpty);
        built.resolver.dispose();
      });

      test('does not read the watch page when the request fails', () async {
        final _FakeHttpClient httpClient = _FakeHttpClient()
          ..getUrlError = const SocketException('offline');
        int lookups = 0;
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
        );

        await expectLater(
          resolver.resolve(
            lv: 'lv123',
            userSession: 'session',
            watchPageLookup:
                ({required String lv, required String userSession}) {
                  lookups += 1;
                  return Future<WatchPageWebSocketUrlResult>.value(
                    const WatchPageWebSocketUrlResult.notFound(),
                  );
                },
          ),
          throwsA(isA<SocketException>()),
        );
        expect(lookups, 0);
        resolver.dispose();
      });
    });

    test('gives up when the response headers never arrive, and aborts the '
        'request (#1035)', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient()
        ..pendingResponse = Completer<HttpClientResponse>();
      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
        responseTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(resolver.dispose);

      await expectLater(
        resolver.resolve(lv: 'lv123'),
        throwsA(isA<TimeoutException>()),
      );
      expect(httpClient.abortCalls, 1);
    });

    test('gives up when the body never ends, and stops reading it '
        '(#1035)', () async {
      final StreamController<List<int>> body = StreamController<List<int>>();
      final _FakeHttpClient httpClient = _FakeHttpClient()
        ..responseStream = body.stream;
      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
        bodyTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(resolver.dispose);
      body.add(utf8.encode('{"data":'));

      await expectLater(
        resolver.resolve(lv: 'lv123'),
        throwsA(isA<TimeoutException>()),
      );
      expect(body.hasListener, isFalse);
    });

    test(
      'still acts on an error status whose body never ends (#1035)',
      () async {
        final StreamController<List<int>> body = StreamController<List<int>>();
        final _FakeHttpClient httpClient = _FakeHttpClient()
          ..responseStatusCode = HttpStatus.serviceUnavailable
          ..responseStream = body.stream;
        final ProgramInfoResolver resolver = ProgramInfoResolver(
          httpClient: httpClient,
          bodyTimeout: const Duration(milliseconds: 10),
        );
        addTearDown(resolver.dispose);

        await expectLater(
          resolver.resolve(lv: 'lv123'),
          throwsA(
            isA<ProgramInfoResolveException>().having(
              (ProgramInfoResolveException error) => error.statusCode,
              'statusCode',
              HttpStatus.serviceUnavailable,
            ),
          ),
        );
        expect(body.hasListener, isFalse);
      },
    );

    test('throws when response has no rooms', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200},
        'data': <String, Object?>{'status': 'onAir', 'rooms': <Object?>[]},
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      await expectLater(
        resolver.resolve(lv: 'lv123', userSession: 'session'),
        throwsA(isA<ProgramInfoResolveException>()),
      );

      resolver.dispose();
    });

    test('throws with title when status is unknown and rooms is empty '
        '(non-ended keeps the WebSocket fallback path)', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200},
        'data': <String, Object?>{
          'title': 'Status Missing',
          'rooms': <Object?>[],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      await expectLater(
        resolver.resolve(lv: 'lv123', userSession: 'session'),
        throwsA(
          isA<ProgramInfoResolveException>().having(
            (ProgramInfoResolveException e) => e.title,
            'title',
            'Status Missing',
          ),
        ),
      );

      resolver.dispose();
    });

    test('throws when room has no viewUri', () async {
      final _FakeHttpClient httpClient = _FakeHttpClient();
      httpClient.responseBody = jsonEncode(<String, Object?>{
        'meta': <String, Object?>{'status': 200},
        'data': <String, Object?>{
          'rooms': <Object?>[<String, Object?>{}],
        },
      });

      final ProgramInfoResolver resolver = ProgramInfoResolver(
        httpClient: httpClient,
      );

      await expectLater(
        resolver.resolve(lv: 'lv123', userSession: 'session'),
        throwsA(isA<ProgramInfoResolveException>()),
      );

      resolver.dispose();
    });
  });

  group('ProgramInfoResolveException', () {
    test('toString includes message', () {
      final ProgramInfoResolveException exception = ProgramInfoResolveException(
        'test error',
      );
      expect(exception.toString(), 'ProgramInfoResolveException: test error');
    });

    test('permanentFailureKind names only the failures that a retry cannot '
        'help with (#1035)', () {
      SessionWsConnectFailureKind? kindOf(
        int? statusCode, {
        bool programNotFound = false,
      }) => ProgramInfoResolveException(
        'test error',
        statusCode: statusCode,
        programNotFound: programNotFound,
      ).permanentFailureKind;

      expect(
        kindOf(404, programNotFound: true),
        SessionWsConnectFailureKind.programNotFound,
      );
      expect(kindOf(401), SessionWsConnectFailureKind.loginRequired);
      expect(kindOf(403), SessionWsConnectFailureKind.notWatchable);
      // A 404 that the watch page did not confirm is not certain.
      for (final int? statusCode in <int?>[null, 404, 429, 500, 503]) {
        expect(kindOf(statusCode), isNull, reason: '$statusCode');
      }
    });
  });
}

/// A resolver with a recording watch page lookup (#1069).
typedef _ResolverWithLookups = ({
  ProgramInfoResolver resolver,
  Future<ProgramInfo> Function() resolve,
  List<String> lookups,
});

String _onAirBodyWithEndAt(Object? endAt) => jsonEncode(<String, Object?>{
  'data': <String, Object?>{
    'status': 'onAir',
    'rooms': <Object?>[
      <String, Object?>{
        'viewUri': 'https://mpn.live.nicovideo.jp/api/view/v4/E1',
      },
    ],
    'endAt': endAt,
  },
});

class _CapturedRequest {
  _CapturedRequest({required this.uri, required this.headers});

  final Uri uri;
  final Map<String, String> headers;
}

class _FakeHttpClient implements HttpClient {
  String responseBody = '';
  int responseStatusCode = 200;

  /// The `Date` header of the response.
  DateTime? responseDate;
  Object? getUrlError;

  /// When set, `close()` waits on it, so a test can withhold the headers.
  Completer<HttpClientResponse>? pendingResponse;

  /// When set, replaces [responseBody], so a test can withhold the end.
  Stream<List<int>>? responseStream;
  int abortCalls = 0;
  final List<_CapturedRequest> requests = <_CapturedRequest>[];

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final Object? error = getUrlError;
    if (error != null) {
      throw error;
    }
    return _FakeHttpClientRequest(uri: url, client: this);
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
  _FakeHttpClientRequest({required this.uri, required this.client});

  @override
  final Uri uri;
  final _FakeHttpClient client;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async {
    final Map<String, String> headerMap = <String, String>{};
    _headers._values.forEach((String key, List<String> values) {
      if (values.isNotEmpty) {
        headerMap[key] = values.first;
      }
    });

    client.requests.add(_CapturedRequest(uri: uri, headers: headerMap));

    final Completer<HttpClientResponse>? pending = client.pendingResponse;
    if (pending != null) {
      return pending.future;
    }
    return _FakeHttpClientResponse(
      statusCode: client.responseStatusCode,
      date: client.responseDate,
      body:
          client.responseStream ??
          Stream<List<int>>.value(utf8.encode(client.responseBody)),
    );
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    client.abortCalls += 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    return super.noSuchMethod(invocation);
  }
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = <String, List<String>>{};

  @override
  DateTime? date;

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
    required Stream<List<int>> body,
    DateTime? date,
  }) : _body = body,
       headers = (_FakeHttpHeaders()..date = date);

  @override
  final int statusCode;
  @override
  final HttpHeaders headers;
  final Stream<List<int>> _body;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _body.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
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
