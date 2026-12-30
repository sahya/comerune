@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comerune/data/connection/watch_page_web_socket_url_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

/// Builds a watch page whose embedded data carries [props], HTML-escaped the
/// same way the real page escapes `data-props`.
String _watchPage(Map<String, Object?> props) {
  final String escaped = const HtmlEscape(
    HtmlEscapeMode.attribute,
  ).convert(jsonEncode(props));
  return '<html><head></head><body>'
      '<script id="embedded-data" data-props="$escaped"></script>'
      '</body></html>';
}

Map<String, Object?> _props({
  Object? webSocketUrl = _absent,
  Object? programStatus = _absent,
  Object? programTitle = _absent,
  Map<String, Object?> program = const <String, Object?>{},
}) {
  final Map<String, Object?> relive = <String, Object?>{};
  if (!identical(webSocketUrl, _absent)) {
    relive['webSocketUrl'] = webSocketUrl;
  }
  return <String, Object?>{
    if (!identical(programStatus, _absent) ||
        !identical(programTitle, _absent) ||
        program.isNotEmpty)
      'program': <String, Object?>{
        if (!identical(programStatus, _absent)) 'status': programStatus,
        if (!identical(programTitle, _absent)) 'title': programTitle,
        ...program,
      },
    'site': <String, Object?>{'relive': relive},
  };
}

const Object _absent = Object();

void main() {
  group('parseWatchPageWebSocketUrl', () {
    test('returns the URL and adds frontend_id=9 when missing', () {
      final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
        _watchPage(
          _props(
            webSocketUrl:
                'wss://a.live2.nicovideo.jp/wsapi/v2/watch/lv1?audience_token=t',
          ),
        ),
      );

      expect(result.status, WatchPageWebSocketUrlStatus.resolved);
      expect(result.url!.host, 'a.live2.nicovideo.jp');
      expect(result.url!.queryParameters['audience_token'], 't');
      expect(result.url!.queryParameters['frontend_id'], '9');
    });

    test('decodes numeric HTML entities in data-props', () {
      final String page =
          '<script id="embedded-data" data-props="'
          '{&#34;site&#34;:{&#34;relive&#34;:{&#34;webSocketUrl&#34;:'
          '&#34;wss:&#x2F;&#x2F;a.live2.nicovideo.jp&#x2F;wsapi&#34;}}}'
          '"></script>';

      final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
        page,
      );

      expect(result.url!.host, 'a.live2.nicovideo.jp');
      expect(result.url!.path, '/wsapi');
    });

    test('keeps an existing frontend_id', () {
      final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
        _watchPage(
          _props(
            webSocketUrl:
                'wss://a.live2.nicovideo.jp/wsapi/v2/watch/lv1?frontend_id=12',
          ),
        ),
      );

      expect(result.url!.queryParameters['frontend_id'], '12');
    });

    test('reports notWatchable when webSocketUrl is empty or null (#654)', () {
      for (final Object? value in <Object?>['', null]) {
        expect(
          parseWatchPageWebSocketUrl(
            _watchPage(_props(webSocketUrl: value)),
          ).status,
          WatchPageWebSocketUrlStatus.notWatchable,
          reason: 'webSocketUrl: $value',
        );
      }
      expect(
        parseWatchPageWebSocketUrl(_watchPage(_props())).status,
        WatchPageWebSocketUrlStatus.notWatchable,
        reason: 'webSocketUrl key missing',
      );
    });

    test('reports an ended program from program.status (#1069)', () {
      final WatchPageWebSocketUrlResult resolved = parseWatchPageWebSocketUrl(
        _watchPage(
          _props(
            webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x',
            programStatus: 'ENDED',
          ),
        ),
      );
      final WatchPageWebSocketUrlResult notWatchable =
          parseWatchPageWebSocketUrl(
            _watchPage(_props(webSocketUrl: '', programStatus: 'ENDED')),
          );

      expect(resolved.status, WatchPageWebSocketUrlStatus.resolved);
      expect(resolved.programEnded, isTrue);
      expect(notWatchable.status, WatchPageWebSocketUrlStatus.notWatchable);
      expect(notWatchable.programEnded, isTrue);
    });

    test('does not report an ended program for any other program.status '
        '(#1069)', () {
      for (final Object? status in <Object?>[
        'ON_AIR',
        'RELEASED',
        'ended',
        '',
        null,
        42,
        _absent,
      ]) {
        expect(
          parseWatchPageWebSocketUrl(
            _watchPage(
              _props(
                webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x',
                programStatus: status,
              ),
            ),
          ).programEnded,
          isFalse,
          reason: 'program.status: $status',
        );
      }
    });

    test('reads the program title, whether or not the page has a URL', () {
      const String title = '架空の番組 <1> & "2" &quot;';
      for (final String url in <String>[
        'wss://a.live2.nicovideo.jp/wsapi/v2/x',
        '',
      ]) {
        final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
          _watchPage(_props(webSocketUrl: url, programTitle: title)),
        );

        expect(result.programTitle, title, reason: 'webSocketUrl: "$url"');
      }
    });

    test('keeps the URL when the page has no usable program title', () {
      for (final Object? title in <Object?>['', '  ', null, 42, _absent]) {
        final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
          _watchPage(
            _props(
              webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x',
              programTitle: title,
            ),
          ),
        );

        expect(result.url, isNotNull, reason: 'program.title: $title');
        expect(result.programTitle, isNull, reason: 'program.title: $title');
      }
    });

    test('reads the broadcaster and the start, whether or not the page has a '
        'URL', () {
      for (final String url in <String>[
        'wss://a.live2.nicovideo.jp/wsapi/v2/x',
        '',
      ]) {
        final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
          _watchPage(
            _props(
              webSocketUrl: url,
              program: <String, Object?>{
                'supplier': <String, Object?>{'name': '架空の放送者 & <1>'},
                'beginTime': 1700000030,
                'vposBaseTime': 1700000000,
              },
            ),
          ),
        );

        final String reason = 'webSocketUrl: "$url"';
        expect(result.broadcasterName, '架空の放送者 & <1>', reason: reason);
        expect(
          result.beginAt,
          DateTime.utc(2023, 11, 14, 22, 13, 50),
          reason: reason,
        );
        expect(
          result.vposBaseAt,
          DateTime.utc(2023, 11, 14, 22, 13, 20),
          reason: reason,
        );
      }
    });

    test('keeps the URL when the broadcaster and the start are unusable', () {
      for (final Map<String, Object?> program in <Map<String, Object?>>[
        <String, Object?>{'title': 'x'},
        <String, Object?>{
          'supplier': null,
          'beginTime': null,
          'vposBaseTime': '',
        },
        <String, Object?>{
          'supplier': <String, Object?>{'name': '  '},
          'beginTime': 1.5,
          'vposBaseTime': <String, Object?>{},
        },
        <String, Object?>{
          'supplier': <String, Object?>{'name': 42},
          'beginTime': 'soon',
          'vposBaseTime': false,
        },
      ]) {
        final WatchPageWebSocketUrlResult result = parseWatchPageWebSocketUrl(
          _watchPage(
            _props(
              webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x',
              program: program,
            ),
          ),
        );

        expect(result.url, isNotNull, reason: '$program');
        expect(result.broadcasterName, isNull, reason: '$program');
        expect(result.beginAt, isNull, reason: '$program');
        expect(result.vposBaseAt, isNull, reason: '$program');
      }
    });

    final Map<String, String> unavailablePages = <String, String>{
      'no embedded-data tag': '<html><body>no data</body></html>',
      'empty data-props': '<script id="embedded-data" data-props=""></script>',
      'malformed JSON': '<script id="embedded-data" data-props="{"></script>',
      'site missing': _watchPage(<String, Object?>{}),
      'relive missing': _watchPage(<String, Object?>{
        'site': <String, Object?>{},
      }),
      'non-string webSocketUrl': _watchPage(_props(webSocketUrl: 42)),
      'URL without host': _watchPage(_props(webSocketUrl: 'not a url')),
      // The session cookie is sent to this URL, so it must be a secure
      // WebSocket on a niconico host.
      'non-wss scheme': _watchPage(
        _props(webSocketUrl: 'ws://a.live2.nicovideo.jp/wsapi/v2/watch/lv1'),
      ),
      'non-niconico host': _watchPage(
        _props(webSocketUrl: 'wss://example.com/wsapi/v2/watch/lv1'),
      ),
      'host that only ends with nicovideo.jp': _watchPage(
        _props(webSocketUrl: 'wss://evilnicovideo.jp/wsapi/v2/watch/lv1'),
      ),
    };
    for (final MapEntry<String, String> page in unavailablePages.entries) {
      test('reports unavailable when ${page.key}', () {
        expect(
          parseWatchPageWebSocketUrl(page.value).status,
          WatchPageWebSocketUrlStatus.unavailable,
        );
      });
    }
  });

  group('WatchPageWebSocketUrlResolver', () {
    late HttpServer server;
    late Uri baseUri;
    late FutureOr<void> Function(HttpRequest request) handler;
    final List<HttpHeaders> receivedHeaders = <HttpHeaders>[];
    final List<String> receivedPaths = <String>[];

    setUp(() async {
      receivedHeaders.clear();
      receivedPaths.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUri = Uri.parse('http://127.0.0.1:${server.port}/watch/');
      server.listen((HttpRequest request) async {
        receivedHeaders.add(request.headers);
        receivedPaths.add(request.uri.path);
        await handler(request);
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    WatchPageWebSocketUrlResolver buildResolver({
      Duration responseTimeout = const Duration(seconds: 8),
      Duration? fetchTimeout,
    }) {
      return WatchPageWebSocketUrlResolver(
        watchPageBaseUri: baseUri,
        responseTimeout: responseTimeout,
        fetchTimeout: fetchTimeout,
      );
    }

    test('fetches the watch page with the session cookie and a desktop UA '
        'and returns the URL', () async {
      handler = (HttpRequest request) async {
        request.response
          ..headers.contentType = ContentType.html
          ..write(
            _watchPage(
              _props(webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x'),
            ),
          );
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 'session-value',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.resolved);
      expect(receivedPaths, <String>['/watch/lv1']);
      expect(
        receivedHeaders.single.value('cookie'),
        'user_session=session-value',
      );
      expect(
        receivedHeaders.single.value('user-agent'),
        WatchPageWebSocketUrlResolver.desktopUserAgent,
      );
    });

    test('follows a redirect on the same host', () async {
      handler = (HttpRequest request) async {
        if (request.uri.path == '/watch/lv1') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set('location', '/watch/moved/lv1');
        } else {
          request.response.write(
            _watchPage(
              _props(webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x'),
            ),
          );
        }
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.resolved);
      expect(receivedHeaders, hasLength(2));
    });

    test('stops at a redirect to the mobile site', () async {
      handler = (HttpRequest request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('location', 'https://sp.live.nicovideo.jp/watch/lv1');
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
      expect(receivedHeaders, hasLength(1));
    });

    test('does not follow a redirect to another host, so the cookie stays '
        'on the watch page host', () async {
      handler = (HttpRequest request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('location', 'https://example.com/watch/lv1');
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
      expect(receivedHeaders, hasLength(1));
    });

    test(
      'does not follow a redirect to another host on the same scheme',
      () async {
        handler = (HttpRequest request) async {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(
              'location',
              'http://localhost:${server.port}/watch/lv1',
            );
          await request.response.close();
        };

        final WatchPageWebSocketUrlResult result = await buildResolver()
            .resolve(lv: 'lv1', userSession: 's');

        expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
        expect(receivedHeaders, hasLength(1));
      },
    );

    test('gives up after too many redirects', () async {
      handler = (HttpRequest request) async {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set('location', '/watch/loop/${receivedPaths.length}');
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
      expect(receivedHeaders, hasLength(6));
    });

    test('reports unavailable for a redirect without a location', () async {
      handler = (HttpRequest request) async {
        request.response.statusCode = HttpStatus.found;
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
    });

    test('reports notFound for a 404 response (#1069)', () async {
      handler = (HttpRequest request) async {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.notFound);
      expect(result.url, isNull);
      expect(result.programEnded, isFalse);
    });

    test('reports unavailable for a non-200 response', () async {
      handler = (HttpRequest request) async {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
    });

    test('reports notWatchable when the page has no WebSocket URL', () async {
      handler = (HttpRequest request) async {
        request.response.write(_watchPage(_props(webSocketUrl: '')));
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.notWatchable);
    });

    test('resolves within the fetch deadline when one is set', () async {
      handler = (HttpRequest request) async {
        request.response.write(
          _watchPage(
            _props(webSocketUrl: 'wss://a.live2.nicovideo.jp/wsapi/v2/x'),
          ),
        );
        await request.response.close();
      };

      final WatchPageWebSocketUrlResult result = await buildResolver(
        fetchTimeout: const Duration(seconds: 5),
      ).resolve(lv: 'lv1', userSession: 's');

      expect(result.status, WatchPageWebSocketUrlStatus.resolved);
    });

    test('stops at the fetch deadline when the body stalls, before the '
        'per-step limit (Issue #1029)', () async {
      handler = (HttpRequest request) async {
        request.response
          ..bufferOutput = false
          ..write('<html>');
        await request.response.flush();
        // Never close: the body read would wait for the per-step limit.
      };

      final Stopwatch stopwatch = Stopwatch()..start();
      final WatchPageWebSocketUrlResult result = await buildResolver(
        responseTimeout: const Duration(seconds: 30),
        fetchTimeout: const Duration(milliseconds: 300),
      ).resolve(lv: 'lv1', userSession: 's');

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('stops at the fetch deadline when the response headers never arrive '
        '(Issue #1029)', () async {
      // Never respond: the request waits for headers until the per-step
      // limit.
      handler = (HttpRequest request) {};

      final Stopwatch stopwatch = Stopwatch()..start();
      final WatchPageWebSocketUrlResult result = await buildResolver(
        responseTimeout: const Duration(seconds: 30),
        fetchTimeout: const Duration(milliseconds: 300),
      ).resolve(lv: 'lv1', userSession: 's');

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('reports unavailable instead of throwing when the connection '
        'fails', () async {
      await server.close(force: true);

      final WatchPageWebSocketUrlResult result = await buildResolver().resolve(
        lv: 'lv1',
        userSession: 's',
      );

      expect(result.status, WatchPageWebSocketUrlStatus.unavailable);
    });
  });
}
