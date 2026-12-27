import 'dart:io';

import 'package:comerune/data/follow/follow_program.dart';
import 'package:comerune/data/follow/follow_program_repository.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FollowProgramRepository.fetchOnAirPrograms logging', () {
    late DebugPrintCallback originalDebugPrint;
    late List<String?> logs;

    setUp(() {
      logs = <String?>[];
      originalDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add(message);
    });

    tearDown(() {
      debugPrint = originalDebugPrint;
    });

    /// Fetches through a local server that answers with [status] and [body].
    Future<List<FollowProgram>> fetch({
      required String body,
      int status = 200,
      String userSession = 'session-secret',
    }) async {
      final HttpServer server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      server.listen((HttpRequest request) {
        request.response
          ..statusCode = status
          ..write(body)
          ..close();
      });
      final FollowProgramRepository repository = FollowProgramRepository(
        httpClient: HttpClient()
          ..connectionFactory = (Uri _, String? _, int? _) =>
              Socket.startConnect(server.address, server.port),
      );
      try {
        return await repository.fetchOnAirPrograms(userSession: userSession);
      } finally {
        repository.dispose();
        await server.close(force: true);
      }
    }

    test('logs the status code', () async {
      expect(await fetch(status: 503, body: 'down'), isEmpty);
      expect(logs, <String>[
        '[FollowProgramRepository] Failed to fetch follow programs: HTTP 503',
      ]);
    });

    test('logs only the type of an exception', () async {
      expect(await fetch(body: 'body-secret'), isEmpty);
      expect(await fetch(body: '{}', userSession: 'session\nsecret'), isEmpty);
      expect(logs, <String>[
        '[FollowProgramRepository] Error fetching follow programs: '
            'FormatException',
        '[FollowProgramRepository] Error fetching follow programs: '
            'FormatException',
      ]);
    });

    test('logs a response without a program list', () async {
      expect(await fetch(body: '[]'), isEmpty);
      expect(await fetch(body: '{"data":{}}'), isEmpty);
      expect(logs, hasLength(2));
      expect(
        logs.toSet().single,
        startsWith(
          '[FollowProgramRepository] Unexpected follow programs response:',
        ),
      );
    });

    test('logs nothing for an empty list', () async {
      expect(await fetch(body: '{"data":{"programs":[]}}'), isEmpty);
      expect(logs, isEmpty);
    });
  });
}
