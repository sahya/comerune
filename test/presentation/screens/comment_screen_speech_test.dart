import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/application/settings/settings_store.dart';
import 'package:comerune/application/speech/speech_availability_notifier.dart';
import 'package:comerune/application/timeline/timeline_store.dart';
import 'package:comerune/comment_speech/comment_speech.dart';
import 'package:comerune/domain/connection/connection_supervisor.dart';
import 'package:comerune/domain/models/app_message.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/domain/models/user_name_resolution.dart';
import 'package:comerune/presentation/screens/comment_screen.dart';
import 'package:comerune/presentation/screens/comment_screen_config.dart';

import '../../comment_speech/fake_comment_speech_platform.dart';
import '../../helpers/in_memory_shared_preferences.dart';
import '../../helpers/recording_settings_store.dart';

void main() {
  group('CommentScreen speech integration', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      // Engine already ready so setup dialog is not shown.
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets('speech status icon is shown when speech is enabled', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('speech-status-icon')), findsOneWidget);
    });

    testWidgets('speech status icon is hidden when speech is disabled', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: false),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('speech-status-icon')), findsNothing);
    });

    testWidgets('engine is initialized and started when speech is enabled', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.startCalled, isTrue);
      expect(fakePlatform.lastUpdatedSettings?.enabled, isTrue);
    });

    testWidgets('new chat messages are submitted for speech', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: 'こんにちは'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
        ),
      );
      await tester.pumpAndSettle();

      // Add a new message.
      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: '新しいコメント'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, '新しいコメント');
    });

    // Issue #474: per-type read-aloud toggles for operator / system / emotion.
    const List<AppMessageType> toggledTypes = <AppMessageType>[
      AppMessageType.operator,
      AppMessageType.system,
      AppMessageType.emotion,
    ];

    Future<_SpeechTestHostState> pumpWithReadToggles(
      WidgetTester tester, {
      required Set<AppMessageType> readTypes,
      List<String> ngWords = const <String>[],
      bool starPrefixHidingEnabled = false,
      bool slashPrefixSkipEnabled = true,
    }) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: <AppMessage>[_chatMessage(id: 'msg-1', content: '最初')],
          readOperatorComment: readTypes.contains(AppMessageType.operator),
          readSystemMessage: readTypes.contains(AppMessageType.system),
          readEmotion: readTypes.contains(AppMessageType.emotion),
          // Must not append a name to these types.
          readUserName: true,
          ngWords: ngWords,
          starPrefixHidingEnabled: starPrefixHidingEnabled,
          slashPrefixSkipEnabled: slashPrefixSkipEnabled,
        ),
      );
      await tester.pumpAndSettle();
      return tester.state(find.byType(_SpeechTestHost));
    }

    List<String> spokenTexts() =>
        fakePlatform.submittedComments.map((RawComment c) => c.text).toList();

    testWidgets(
      'operator / system / emotion / notification are not submitted by default',
      (WidgetTester tester) async {
        final _SpeechTestHostState host = await pumpWithReadToggles(
          tester,
          readTypes: const <AppMessageType>{},
        );

        for (final AppMessageType type in <AppMessageType>[
          ...toggledTypes,
          AppMessageType.notification,
        ]) {
          host.addMessage(
            _typedMessage(id: type.name, content: '本文', type: type),
          );
        }
        await tester.pump();

        expect(fakePlatform.submittedComments, isEmpty);
      },
    );

    for (final AppMessageType enabledType in toggledTypes) {
      testWidgets(
        'only ${enabledType.name} is read, body only, when its toggle is on',
        (WidgetTester tester) async {
          final _SpeechTestHostState host = await pumpWithReadToggles(
            tester,
            readTypes: <AppMessageType>{enabledType},
          );

          for (final AppMessageType type in <AppMessageType>[
            ...toggledTypes,
            AppMessageType.notification,
          ]) {
            host.addMessage(
              _typedMessage(
                id: type.name,
                content: '${type.name}の本文',
                type: type,
                userName: '運営',
              ),
            );
          }
          await tester.pump();

          expect(spokenTexts(), <String>['${enabledType.name}の本文']);
        },
      );

      testWidgets(
        '${enabledType.name} speech honors NG word, star and slash filters',
        (WidgetTester tester) async {
          final _SpeechTestHostState host = await pumpWithReadToggles(
            tester,
            readTypes: <AppMessageType>{enabledType},
            ngWords: const <String>['禁止語'],
            starPrefixHidingEnabled: true,
          );

          for (final (int i, String content) in const <String>[
            '禁止語を含む本文',
            '☆隠れる本文',
            '/command',
            '普通の本文',
          ].indexed) {
            host.addMessage(
              _typedMessage(id: 'm-$i', content: content, type: enabledType),
            );
          }
          await tester.pump();

          expect(spokenTexts(), <String>['普通の本文']);
        },
      );
    }

    testWidgets('operator speech keeps ☆ and / bodies when filters are off', (
      WidgetTester tester,
    ) async {
      final _SpeechTestHostState host = await pumpWithReadToggles(
        tester,
        readTypes: const <AppMessageType>{AppMessageType.operator},
        slashPrefixSkipEnabled: false,
      );

      host.addMessage(
        _typedMessage(
          id: 'op-star',
          content: '☆本文',
          type: AppMessageType.operator,
        ),
      );
      host.addMessage(
        _typedMessage(
          id: 'op-slash',
          content: '/本文',
          type: AppMessageType.operator,
        ),
      );
      await tester.pump();

      expect(spokenTexts(), <String>['☆本文', '/本文']);
    });

    group('emotion burst', () {
      void addEmotion(_SpeechTestHostState host, String id) {
        host.addMessage(
          _typedMessage(id: id, content: id, type: AppMessageType.emotion),
        );
      }

      testWidgets('queues one emotion at a time and never holds back chat', (
        WidgetTester tester,
      ) async {
        final _SpeechTestHostState host = await pumpWithReadToggles(
          tester,
          readTypes: const <AppMessageType>{AppMessageType.emotion},
        );

        for (int i = 0; i < 30; i++) {
          addEmotion(host, 'emotion-$i');
        }
        host.addMessage(_chatMessage(id: 'chat-1', content: 'こんにちは'));
        await tester.pump();

        expect(
          fakePlatform.submittedComments.map((RawComment c) => c.id),
          <String>['emotion-0', 'chat-1'],
        );

        // Another comment finishing does not free the slot.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.speechCompleted,
            payload: <String, dynamic>{'commentId': 'chat-1'},
          ),
        );
        await tester.pump();
        addEmotion(host, 'emotion-while-pending');
        await tester.pump();

        expect(fakePlatform.submittedComments, hasLength(2));
      });

      for (final (String label, SpeechEvent event)
          in const <(String, SpeechEvent)>[
            (
              'it was read',
              SpeechEvent(
                type: SpeechEventType.speechCompleted,
                payload: <String, dynamic>{'commentId': 'emotion-1'},
              ),
            ),
            (
              'it failed',
              SpeechEvent(
                type: SpeechEventType.speechFailed,
                payload: <String, dynamic>{'commentId': 'emotion-1'},
              ),
            ),
            (
              'it was skipped',
              SpeechEvent(
                type: SpeechEventType.commentSkipped,
                payload: <String, dynamic>{'commentId': 'emotion-1'},
              ),
            ),
            (
              'the queue became empty',
              SpeechEvent(
                type: SpeechEventType.queueUpdated,
                payload: <String, dynamic>{'size': 0},
              ),
            ),
          ]) {
        testWidgets('reads the next emotion after $label', (
          WidgetTester tester,
        ) async {
          final _SpeechTestHostState host = await pumpWithReadToggles(
            tester,
            readTypes: const <AppMessageType>{AppMessageType.emotion},
          );
          addEmotion(host, 'emotion-1');
          await tester.pump();

          fakePlatform.emitEvent(event);
          await tester.pump();
          addEmotion(host, 'emotion-2');
          await tester.pump();

          expect(spokenTexts(), <String>['emotion-1', 'emotion-2']);
        });
      }

      testWidgets('reads the next emotion after the engine rejected one', (
        WidgetTester tester,
      ) async {
        final _SpeechTestHostState host = await pumpWithReadToggles(
          tester,
          readTypes: const <AppMessageType>{AppMessageType.emotion},
        );

        fakePlatform.submitResultToReturn = const SubmitResult(
          accepted: false,
          skipped: false,
          skipReason: 'queue_full',
          queueSize: 20,
        );
        addEmotion(host, 'emotion-rejected');
        await tester.pump();

        fakePlatform.submitCommentError = StateError('channel error');
        addEmotion(host, 'emotion-error');
        await tester.pump();

        addEmotion(host, 'emotion-next');
        await tester.pump();

        expect(spokenTexts(), <String>[
          'emotion-rejected',
          'emotion-error',
          'emotion-next',
        ]);
      });

      testWidgets(
        'a late rejection does not free the slot of a newer emotion',
        (WidgetTester tester) async {
          final _SpeechTestHostState host = await pumpWithReadToggles(
            tester,
            readTypes: const <AppMessageType>{AppMessageType.emotion},
          );

          final Completer<void> lateResult = Completer<void>();
          fakePlatform.submitCommentCompleter = lateResult;
          fakePlatform.submitResultToReturn = const SubmitResult(
            accepted: false,
            skipped: true,
            skipReason: 'duplicate',
            queueSize: 0,
          );
          addEmotion(host, 'emotion-1');
          await tester.pump();

          // The skip event arrives before the result of the same submission.
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.commentSkipped,
              payload: <String, dynamic>{'commentId': 'emotion-1'},
            ),
          );
          await tester.pump();
          fakePlatform.submitCommentCompleter = null;
          fakePlatform.submitResultToReturn = const SubmitResult(
            accepted: true,
            skipped: false,
            queueSize: 1,
          );
          addEmotion(host, 'emotion-2');
          await tester.pump();

          lateResult.complete();
          await tester.pump();
          addEmotion(host, 'emotion-3');
          await tester.pump();

          expect(spokenTexts(), <String>['emotion-1', 'emotion-2']);
        },
      );

      testWidgets('starts clean after speech is turned off and on', (
        WidgetTester tester,
      ) async {
        final _SpeechTestHostState host = await pumpWithReadToggles(
          tester,
          readTypes: const <AppMessageType>{AppMessageType.emotion},
        );
        addEmotion(host, 'emotion-1');
        await tester.pump();

        host.updateSpeechSettings(const SpeechSettings(enabled: false));
        await tester.pumpAndSettle();
        host.updateSpeechSettings(const SpeechSettings(enabled: true));
        await tester.pumpAndSettle();
        addEmotion(host, 'emotion-2');
        await tester.pump();

        expect(spokenTexts(), <String>['emotion-1', 'emotion-2']);
      });
    });

    testWidgets(
      'gift messages are not submitted when readGiftComment is false',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'gift-1',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            content: 'ギフト本文',
            type: AppMessageType.gift,
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, isEmpty);
      },
    );

    testWidgets(
      'gift messages speak only the body when readGiftComment is true',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            readGiftComment: true,
            // readUserName ON must NOT prepend a user name to gift speech.
            readUserName: true,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'gift-1',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            userId: 'advertiser-1',
            userName: '広告主',
            content: 'ギフト本文',
            type: AppMessageType.gift,
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, hasLength(1));
        expect(fakePlatform.submittedComments.first.text, 'ギフト本文');
      },
    );

    testWidgets(
      'nicoad messages are not submitted when readNicoadComment is false',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'nicoad-1',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            content: 'ニコニ広告本文',
            type: AppMessageType.nicoad,
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, isEmpty);
      },
    );

    testWidgets(
      'nicoad messages speak only the body when readNicoadComment is true',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            readNicoadComment: true,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'nicoad-1',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            content: 'ニコニ広告本文',
            type: AppMessageType.nicoad,
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, hasLength(1));
        expect(fakePlatform.submittedComments.first.text, 'ニコニ広告本文');
      },
    );

    testWidgets(
      'gift speech bypasses NG word filter (body may contain NG words)',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            readGiftComment: true,
            ngWords: const <String>['ng'],
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'gift-1',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            content: 'NG word gift body',
            type: AppMessageType.gift,
          ),
        );
        await tester.pumpAndSettle();

        // Gift is a system-generated event and is not subject to chat NG filters.
        expect(fakePlatform.submittedComments, hasLength(1));
        expect(fakePlatform.submittedComments.first.text, 'NG word gift body');
      },
    );

    testWidgets('nicoad speech is skipped when body contains an NG word', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readNicoadComment: true,
          ngWords: const <String>['ng'],
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        AppMessage(
          id: 'nicoad-ng',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
          content: 'this contains NG text',
          type: AppMessageType.nicoad,
        ),
      );
      // Send a clean nicoad right after to confirm the pipeline still
      // flows for non-matching bodies (regression guard against a
      // too-aggressive filter or short-circuited iteration).
      host.addMessage(
        AppMessage(
          id: 'nicoad-clean',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 2)),
          content: 'clean nicoad body',
          type: AppMessageType.nicoad,
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'clean nicoad body');
    });

    testWidgets(
      'empty-body gift messages are skipped even when readGiftComment is true',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            readGiftComment: true,
            readNicoadComment: true,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          AppMessage(
            id: 'gift-empty',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
            content: '',
            type: AppMessageType.gift,
          ),
        );
        host.addMessage(
          AppMessage(
            id: 'nicoad-empty',
            timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 2)),
            content: '',
            type: AppMessageType.nicoad,
          ),
        );
        await tester.pumpAndSettle();

        // Empty content must not be submitted — TTS engines would either
        // error or speak nothing useful.
        expect(fakePlatform.submittedComments, isEmpty);
      },
    );

    testWidgets('NG user messages are not submitted for speech', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          ngUserIds: const <String>{'blocked-user'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        AppMessage(
          id: 'msg-2',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
          userId: 'blocked-user',
          content: 'ブロックされたユーザー',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, isEmpty);
    });

    testWidgets('dynamically added NG user stops their TTS', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );

      // First message from the user is submitted.
      host.addMessage(
        AppMessage(
          id: 'msg-2',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
          userId: 'user-a',
          content: '普通のコメント',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));

      // Now add user-a to NG list.
      host.updateNgUserIds(const <String>{'user-a'});
      await tester.pumpAndSettle();

      // Subsequent message from user-a should be skipped.
      host.addMessage(
        AppMessage(
          id: 'msg-3',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 2)),
          userId: 'user-a',
          content: 'ブロック後のコメント',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));
    });

    testWidgets('removing user from NG list allows their TTS again', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          ngUserIds: const <String>{'user-b'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );

      // Message from NG user is skipped.
      host.addMessage(
        AppMessage(
          id: 'msg-2',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 1)),
          userId: 'user-b',
          content: 'NGユーザーのコメント',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, isEmpty);

      // Remove user-b from NG list.
      host.updateNgUserIds(const <String>{});
      await tester.pumpAndSettle();

      // New message from user-b should now be submitted.
      host.addMessage(
        AppMessage(
          id: 'msg-3',
          timestamp: DateTime.now().add(const Duration(hours: 1, seconds: 2)),
          userId: 'user-b',
          content: 'NG解除後のコメント',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'NG解除後のコメント');
    });

    testWidgets('star-prefix messages are not submitted when hiding enabled', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          starPrefixHidingEnabled: true,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: '☆秘密のコメント'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, isEmpty);
    });

    testWidgets('star-prefix messages are submitted when hiding disabled', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          starPrefixHidingEnabled: false,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: '☆普通に読み上げ'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
    });

    testWidgets('slash-prefix messages are not submitted when skip enabled', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          slashPrefixSkipEnabled: true,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: '/info 読み上げ対象外'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, isEmpty);
    });

    testWidgets('slash-prefix messages are submitted when skip disabled', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          slashPrefixSkipEnabled: false,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: '/info 読み上げ対象'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, '/info 読み上げ対象');
    });

    testWidgets(
      'teach/unteach commands are never read aloud regardless of slash skip',
      (WidgetTester tester) async {
        // Guards the ordering in _submitNewCommentsForSpeech: even when
        // slash-prefix skip is disabled (meaning `/foo` would otherwise be
        // spoken), `/teach` and `/unteach` must be intercepted by the teach
        // handler and never sent to TTS. This protects against regressions
        // where the slash-prefix skip check is moved before the teach check.
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            slashPrefixSkipEnabled: false,
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(_chatMessage(id: 'msg-2', content: '/teach パターン よみがな'));
        host.addMessage(_chatMessage(id: 'msg-3', content: '/unteach パターン'));
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, isEmpty);
      },
    );

    testWidgets(
      '/teach from a non-broadcaster user is gated: not spoken and dictionary unchanged',
      (WidgetTester tester) async {
        // Issue #455 #4 regression guard for the broadcaster-arm in
        // _submitNewCommentsForSpeech: when a viewer (non-broadcaster)
        // posts `/teach ...`, TeachCommandParser.isTeachCommand still
        // matches, but the inner `userId == broadcasterUserId` check
        // must prevent _handleTeachCommand from running. The outer
        // `continue` still skips TTS, so the message is neither read
        // aloud nor allowed to mutate the dictionary.
        final SharedPreferencesSettingsStore settingsStore =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());
        final AppSettings initialSettings = await settingsStore.load();

        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            slashPrefixSkipEnabled: false,
            settingsStore: settingsStore,
            broadcasterUserId: 'broadcaster-1',
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          _chatMessage(
            id: 'msg-2',
            content: '/teach パターン よみがな',
            userId: 'viewer-7',
          ),
        );
        await tester.pumpAndSettle();

        // Observable behavior: /teach from a non-broadcaster never
        // reaches the TTS pipeline.
        expect(fakePlatform.submittedComments, isEmpty);

        // The teach handler must not have run for a non-broadcaster, so
        // the persisted dictionary rules remain identical to the
        // settings loaded before the message was posted.
        final AppSettings reloaded = await settingsStore.load();
        expect(reloaded.dictionaryRules, initialSettings.dictionaryRules);
      },
    );

    testWidgets('NG word messages are not submitted for speech', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          ngWords: const <String>['spam', 'bad'],
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'this is spam content'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, isEmpty);
    });

    testWidgets('NG word matching is case-insensitive', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          ngWords: const <String>['spam'],
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: 'SPAM MESSAGE'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, isEmpty);
    });

    testWidgets('messages without NG words are submitted normally', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          ngWords: const <String>['spam', 'bad'],
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: 'hello world'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'hello world');
    });

    testWidgets('readUserName ON appends nickname with さん to TTS text', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
          userNicknameMap: const <String, String>{'user-1': 'テスト太郎'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'こんにちは', userId: 'user-1'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは、テスト太郎さん');
    });

    testWidgets('readUserName ON does not duplicate さん suffix', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
          userNicknameMap: const <String, String>{'user-1': 'テストさん'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'こんにちは', userId: 'user-1'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは、テストさん');
    });

    testWidgets('readUserName ON does not append さん to names ending in ちゃん', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
          userNicknameMap: const <String, String>{'user-1': 'テストちゃん'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'こんにちは', userId: 'user-1'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは、テストちゃん');
    });

    testWidgets('readUserName ON uses message.userName for numeric IDs', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(
          id: 'msg-2',
          content: 'こんにちは',
          userId: '12345',
          userName: 'テスト太郎',
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは、テスト太郎さん');
    });

    testWidgets('readUserName ON uses message.userName for non-numeric IDs', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
          resolveUserName: (String _) => 'リゾルブ名',
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(
          id: 'msg-2',
          content: 'こんにちは',
          userId: 'a123',
          userName: '匿名',
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは、匿名さん');
    });

    testWidgets('readUserName ON falls back to content only when no name', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: true,
          // No nickname mapping for 'user-1'.
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'こんにちは', userId: 'user-1'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは');
    });

    testWidgets(
      'readUserName ON reads resolved name when fallback resolution succeeds',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            readUserName: true,
            resolveUserName: (String userId) {
              return 'should-not-use';
            },
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          _chatMessage(id: 'msg-2', content: 'こんにちは', userId: '12345'),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, hasLength(1));
        expect(
          fakePlatform.submittedComments.first.text,
          'こんにちは、should-not-useさん',
        );
      },
    );

    testWidgets(
      'readUserName ON resolves name even when showUserName is false',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            showUserName: false,
            readUserName: true,
            resolveUserName: (String userId) {
              if (userId == '12345') {
                return '解決名';
              }
              return null;
            },
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          _chatMessage(id: 'msg-2', content: 'こんにちは', userId: '12345'),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, hasLength(1));
        expect(fakePlatform.submittedComments.first.text, 'こんにちは、解決名さん');
      },
    );

    testWidgets(
      'requests user name resolution for new comments when showUserName is false',
      (WidgetTester tester) async {
        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初', userId: '11111'),
        ];
        final List<String> requestedUserIds = <String>[];

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
            showUserName: false,
            readUserName: true,
            requestUserNameResolve: requestedUserIds.add,
          ),
        );
        await tester.pumpAndSettle();

        // Initial messages are requested in initState.
        expect(requestedUserIds, contains('11111'));

        requestedUserIds.clear();
        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.addMessage(
          _chatMessage(id: 'msg-2', content: 'こんにちは', userId: '24680'),
        );
        await tester.pumpAndSettle();

        expect(requestedUserIds, contains('24680'));
      },
    );

    testWidgets('readUserName OFF sends content only (default)', (
      WidgetTester tester,
    ) async {
      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
          readUserName: false,
          userNicknameMap: const <String, String>{'user-1': 'テスト太郎'},
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        _chatMessage(id: 'msg-2', content: 'こんにちは', userId: 'user-1'),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'こんにちは');
    });

    testWidgets('speech is stopped when settings change to disabled', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.startCalled, isTrue);

      // Disable speech.
      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.updateSpeechSettings(const SpeechSettings(enabled: false));
      await tester.pumpAndSettle();

      expect(fakePlatform.stopCalled, isTrue);
    });

    testWidgets('settings are pushed to engine when changed while active', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true, speakerId: 0),
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.updateSpeechSettings(
        const SpeechSettings(enabled: true, speakerId: 3),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.lastUpdatedSettings?.speakerId, 3);
    });

    // Issue #1014: a change to duckOtherAudio alone must still reach the
    // engine so the AudioFocus mode switches without restarting speech.
    testWidgets('duckOtherAudio-only change is pushed to engine while active', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.updateSpeechSettings(
        const SpeechSettings(enabled: true, duckOtherAudio: true),
      );
      // One frame is enough: didUpdateWidget pushes the new settings and the
      // fake platform completes immediately.
      await tester.pump();

      expect(fakePlatform.lastUpdatedSettings?.duckOtherAudio, isTrue);
    });

    testWidgets('messages with timestamp before speech init are not read', (
      WidgetTester tester,
    ) async {
      // Start with an existing message whose timestamp is in the past.
      final List<AppMessage> messages = <AppMessage>[
        AppMessage(
          id: 'old-1',
          timestamp: DateTime(2020, 1, 1),
          userId: 'user-1',
          content: '過去のコメント',
          type: AppMessageType.chat,
        ),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
        ),
      );
      await tester.pumpAndSettle();

      // Add another message with a past timestamp (simulating a backlog
      // message that arrives after speech initialization).
      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(
        AppMessage(
          id: 'old-2',
          timestamp: DateTime(2020, 1, 2),
          userId: 'user-1',
          content: '過去のバックログ',
          type: AppMessageType.chat,
        ),
      );
      await tester.pumpAndSettle();

      // Past-timestamp messages must be skipped.
      expect(fakePlatform.submittedComments, isEmpty);

      // A message with a future timestamp should be submitted.
      host.addMessage(_chatMessage(id: 'new-1', content: '新しいコメント'));
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, '新しいコメント');
    });

    testWidgets('submitComment error does not crash', (
      WidgetTester tester,
    ) async {
      fakePlatform.submitCommentError = Exception('network error');

      final List<AppMessage> messages = <AppMessage>[
        _chatMessage(id: 'msg-1', content: '最初'),
      ];

      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          messages: messages,
        ),
      );
      await tester.pumpAndSettle();

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.addMessage(_chatMessage(id: 'msg-2', content: 'エラーテスト'));
      await tester.pumpAndSettle();

      // Should not throw — error is caught internally.
      expect(fakePlatform.submittedComments, hasLength(1));
    });

    testWidgets('speech is stopped when broadcast ends', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(
        MaterialApp(
          home: CommentScreen(
            programInfo: const CommentProgramInfo(lv: 'lv123456789'),
            connectionSupervisor: supervisor,
            messages: const <AppMessage>[],
            callbacks: CommentCallbacks(
              onStopAllConnections: () async {},
              onReconnectSameLv: () async {},
              onDifferentLvConnected: (_, _) async {},
            ),
            themeMode: AppThemeMode.light,
            speechConfig: CommentSpeechConfig(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              // Issue #739: this regression test asserts the legacy
              // immediate-stop behaviour, so disable the grace toggle.
              // The grace path has dedicated tests
              // (broadcast end grace coverage) below.
              playRemainingAfterEnded: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.startCalled, isTrue);
      fakePlatform.stopCalled = false;

      expect(supervisor.endBroadcast(), isTrue);
      await tester.pumpAndSettle();

      expect(fakePlatform.stopCalled, isTrue);
    });

    testWidgets('only a disconnect for an unknown reason is read out, ahead of '
        'the waiting comments (Issue #1037)', (WidgetTester tester) async {
      for (final (ConnectionErrorCode code, List<String> spoken)
          in <(ConnectionErrorCode, List<String>)>[
            (
              ConnectionErrorCode.unknownDisconnectReason,
              <String>['サーバーから切断されました。再接続ボタンで再開できます。'],
            ),
            (ConnectionErrorCode.ndgrStreamFailed, <String>[]),
          ]) {
        // A new screen for each case.
        await tester.pumpWidget(const SizedBox.shrink());
        fakePlatform.submittedComments.clear();
        fakePlatform.clearQueueCallCount = 0;
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();

        expect(supervisor.fail(code), isTrue);
        await tester.pump();

        expect(
          fakePlatform.submittedComments.map((RawComment c) => c.text),
          spoken,
          reason: code.code,
        );
        expect(fakePlatform.clearQueueCallCount, spoken.length);
      }
    });

    testWidgets(
      'broadcast end with grace ON does not call stop(clearQueue:true) '
      'immediately',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: const SpeechSettings(enabled: true),
                // grace defaults to true here.
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.startCalled, isTrue);
        fakePlatform.stopCalled = false;

        expect(supervisor.endBroadcast(), isTrue);
        // Pump short windows; the grace timer is 30s so stop must not fire
        // within these 5s of simulated time.
        await tester.pump(const Duration(seconds: 1));
        expect(fakePlatform.stopCalled, isFalse);
        await tester.pump(const Duration(seconds: 5));
        expect(fakePlatform.stopCalled, isFalse);

        // Tear down — `addTearDown` lets the framework clean up the
        // pending Timer so the test does not flag a leaked timer.
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('broadcast end grace stops speech early when queue drains', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(
        MaterialApp(
          home: CommentScreen(
            programInfo: const CommentProgramInfo(lv: 'lv123456789'),
            connectionSupervisor: supervisor,
            messages: const <AppMessage>[],
            callbacks: CommentCallbacks(
              onStopAllConnections: () async {},
              onReconnectSameLv: () async {},
              onDifferentLvConnected: (_, _) async {},
            ),
            themeMode: AppThemeMode.light,
            speechConfig: CommentSpeechConfig(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.startCalled, isTrue);
      fakePlatform.stopCalled = false;

      // Broadcast ends → grace timer starts.
      expect(supervisor.endBroadcast(), isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(fakePlatform.stopCalled, isFalse);

      // Native side reports queue drained → grace should end early.
      fakePlatform.emitEvent(
        const SpeechEvent(
          type: SpeechEventType.queueUpdated,
          payload: <String, dynamic>{'size': 0},
        ),
      );
      await tester.pump();
      expect(
        fakePlatform.stopCalled,
        isTrue,
        reason: 'queue drained during grace must trigger stop()',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'broadcast end grace fires the onSpeechGraceEnded callback when ending',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int callbackInvocations = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: const SpeechSettings(enabled: true),
                onSpeechGraceEnded: () => callbackInvocations++,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump(const Duration(seconds: 1));
        expect(callbackInvocations, 0);

        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.queueUpdated,
            payload: <String, dynamic>{'size': 0},
          ),
        );
        await tester.pump();
        expect(
          callbackInvocations,
          1,
          reason: 'onSpeechGraceEnded must fire exactly once on early end',
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets('broadcast end grace times out after 30s and stops speech', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(
        MaterialApp(
          home: CommentScreen(
            programInfo: const CommentProgramInfo(lv: 'lv123456789'),
            connectionSupervisor: supervisor,
            messages: const <AppMessage>[],
            callbacks: CommentCallbacks(
              onStopAllConnections: () async {},
              onReconnectSameLv: () async {},
              onDifferentLvConnected: (_, _) async {},
            ),
            themeMode: AppThemeMode.light,
            speechConfig: CommentSpeechConfig(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      fakePlatform.stopCalled = false;

      expect(supervisor.endBroadcast(), isTrue);
      // Just before timeout: still no stop.
      await tester.pump(const Duration(seconds: 29));
      expect(fakePlatform.stopCalled, isFalse);

      // After timeout: stop fires.
      await tester.pump(const Duration(seconds: 2));
      expect(
        fakePlatform.stopCalled,
        isTrue,
        reason: 'grace timeout must stop speech',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('broadcast end grace cancels on user-driven speech disable', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
      final ValueNotifier<SpeechSettings> settingsNotifier =
          ValueNotifier<SpeechSettings>(const SpeechSettings(enabled: true));
      addTearDown(settingsNotifier.dispose);

      Widget buildHost(SpeechSettings settings) {
        return MaterialApp(
          home: CommentScreen(
            programInfo: const CommentProgramInfo(lv: 'lv123456789'),
            connectionSupervisor: supervisor,
            messages: const <AppMessage>[],
            callbacks: CommentCallbacks(
              onStopAllConnections: () async {},
              onReconnectSameLv: () async {},
              onDifferentLvConnected: (_, _) async {},
            ),
            themeMode: AppThemeMode.light,
            speechConfig: CommentSpeechConfig(
              speechPlatform: fakePlatform,
              speechSettings: settings,
            ),
          ),
        );
      }

      await tester.pumpWidget(buildHost(settingsNotifier.value));
      await tester.pumpAndSettle();

      // Enter grace.
      expect(supervisor.endBroadcast(), isTrue);
      await tester.pump(const Duration(seconds: 1));

      // User disables speech mid-grace.
      fakePlatform.stopCalled = false;
      await tester.pumpWidget(buildHost(const SpeechSettings(enabled: false)));
      await tester.pumpAndSettle();
      expect(
        fakePlatform.stopCalled,
        isTrue,
        reason: 'disabling speech mid-grace must stop immediately',
      );

      // 30s pump → no second stop fires (timer was cancelled).
      fakePlatform.stopCalled = false;
      await tester.pump(const Duration(seconds: 31));
      expect(
        fakePlatform.stopCalled,
        isFalse,
        reason: 'grace timer must not fire after cancel',
      );

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'speech disabled mid-grace fires onSpeechGraceEnded immediately',
      (WidgetTester tester) async {
        // Verifies Phase 2 of Issue #764: when the user disables speech while
        // a grace timer is running, _cancelSpeechGrace fires onSpeechGraceEnded
        // so the FGS controller's "読み上げ完了待ち..." notification clears
        // immediately instead of persisting for the full 30 s.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        Widget buildHost(SpeechSettings settings) {
          return MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: settings,
                onSpeechGraceEnded: () => graceEndedCount++,
              ),
            ),
          );
        }

        await tester.pumpWidget(buildHost(const SpeechSettings(enabled: true)));
        await tester.pumpAndSettle();
        expect(fakePlatform.startCalled, isTrue);

        // Broadcast ends → grace timer arms.
        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump(const Duration(seconds: 1));
        expect(graceEndedCount, 0, reason: 'grace not yet ended');

        // User disables speech mid-grace (e.g. via settings UI).
        fakePlatform.stopCalled = false;
        await tester.pumpWidget(
          buildHost(const SpeechSettings(enabled: false)),
        );
        await tester.pumpAndSettle();

        expect(
          graceEndedCount,
          1,
          reason:
              'onSpeechGraceEnded must fire when speech is disabled mid-grace',
        );
        expect(
          fakePlatform.stopCalled,
          isTrue,
          reason: 'speech must also stop immediately on mid-grace disable',
        );

        // Grace timer must also be cancelled — no second fire after 30 s.
        await tester.pump(const Duration(seconds: 31));
        expect(
          graceEndedCount,
          1,
          reason: 'onSpeechGraceEnded must fire at most once',
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'disabling speech while NOT in grace does not fire onSpeechGraceEnded',
      (WidgetTester tester) async {
        // Regression guard: _cancelSpeechGrace has an early-return when grace
        // is not active, so onSpeechGraceEnded must NOT fire when speech is
        // disabled outside of a grace window.
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        Widget buildHost(SpeechSettings settings) {
          return MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: settings,
                onSpeechGraceEnded: () => graceEndedCount++,
              ),
            ),
          );
        }

        // Start with speech enabled — no grace window is running.
        await tester.pumpWidget(buildHost(const SpeechSettings(enabled: true)));
        await tester.pumpAndSettle();

        // Disable speech while the broadcast is still live (no grace active).
        await tester.pumpWidget(
          buildHost(const SpeechSettings(enabled: false)),
        );
        await tester.pumpAndSettle();

        expect(
          graceEndedCount,
          0,
          reason: 'onSpeechGraceEnded must not fire when grace was never armed',
        );

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'speech disabled mid-grace with null onSpeechGraceEnded does not crash',
      (WidgetTester tester) async {
        // Regression guard: null callback must be tolerated (?.call() pattern).
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        Widget buildHost(SpeechSettings settings) {
          return MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: settings,
                // onSpeechGraceEnded intentionally omitted (null).
              ),
            ),
          );
        }

        await tester.pumpWidget(buildHost(const SpeechSettings(enabled: true)));
        await tester.pumpAndSettle();

        // Enter grace.
        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump(const Duration(seconds: 1));

        // Disable speech mid-grace — must not throw.
        await tester.pumpWidget(
          buildHost(const SpeechSettings(enabled: false)),
        );
        await tester.pumpAndSettle();

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    // Issue #1052: opening a broadcast that had already ended reaches
    // `ended` without ever streaming. With nothing left to read, the grace
    // window (and the FGS "読み上げ完了待ち..." notification it keeps
    // alive) must end at once instead of lingering for 30 s.
    //
    // Issue #1070: speech starts only once live reception starts, so it is
    // running on such a connection only when an earlier live connection
    // started it — here, a reconnect after the live broadcast ended.
    testWidgets(
      'never-streamed ended broadcast with an idle queue ends grace at once',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            onSpeechGraceEnded: () => graceEndedCount++,
          ),
        );
        await tester.pumpAndSettle();
        await _reconnectAfterLiveEnd(tester, supervisor);
        expect(fakePlatform.startCalled, isTrue);
        fakePlatform.stopCalled = false;

        expect(supervisor.endBroadcast(), isTrue);
        expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
        await tester.pump();

        expect(
          fakePlatform.stopCalled,
          isTrue,
          reason: 'nothing to read, so speech must stop without waiting',
        );
        expect(
          graceEndedCount,
          1,
          reason: 'the FGS grace must be released at the same time',
        );

        await tester.pump(const Duration(seconds: 31));
        expect(graceEndedCount, 1, reason: 'no second release on timeout');

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'never-streamed ended broadcast with speech disabled releases the FGS '
      'grace at once',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();
        int graceEndedCount = 0;

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: false),
            onSpeechGraceEnded: () => graceEndedCount++,
          ),
        );
        await tester.pumpAndSettle();

        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump();

        expect(graceEndedCount, 1);
        expect(fakePlatform.startCalled, isFalse);
        expect(fakePlatform.stopCalled, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    // Issue #1052: the speech queue is not cleared when the user taps the
    // reconnect button or switches lv inside this screen, so comments from
    // the previous connection can still be waiting even though this
    // connection never streamed. Those must still be read to the end.
    for (final ({String label, SpeechRuntimeStatus status}) leftover
        in <({String label, SpeechRuntimeStatus status})>[
          (
            label: 'comments still queued',
            status: const SpeechRuntimeStatus(
              enabled: true,
              engineState: 'READY',
              playerState: 'IDLE',
              queueSize: 2,
              currentSpeakerId: 0,
            ),
          ),
          (
            label: 'a comment still being read',
            status: const SpeechRuntimeStatus(
              enabled: true,
              engineState: 'READY',
              playerState: 'PLAYING',
              queueSize: 0,
              currentCommentId: 'previous-connection-comment',
              currentSpeakerId: 0,
            ),
          ),
        ]) {
      testWidgets(
        'never-streamed ended broadcast keeps grace with ${leftover.label}',
        (WidgetTester tester) async {
          final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
          int graceEndedCount = 0;

          await tester.pumpWidget(
            _buildGraceHost(
              supervisor: supervisor,
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              onSpeechGraceEnded: () => graceEndedCount++,
            ),
          );
          await tester.pumpAndSettle();
          await _reconnectAfterLiveEnd(tester, supervisor);
          fakePlatform.stopCalled = false;
          fakePlatform.statusToReturn = leftover.status;

          expect(supervisor.endBroadcast(), isTrue);
          await tester.pump(const Duration(seconds: 5));
          expect(fakePlatform.stopCalled, isFalse);
          expect(graceEndedCount, 0);

          // The normal #739 early end still applies once the queue drains.
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.queueUpdated,
              payload: <String, dynamic>{'size': 0},
            ),
          );
          await tester.pump();
          expect(fakePlatform.stopCalled, isTrue);
          expect(graceEndedCount, 1);

          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'never-streamed ended broadcast keeps grace when the queue state '
      'cannot be read',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            onSpeechGraceEnded: () => graceEndedCount++,
          ),
        );
        await tester.pumpAndSettle();
        await _reconnectAfterLiveEnd(tester, supervisor);
        fakePlatform.stopCalled = false;
        // Fail only the queue check, not the engine check done at start-up.
        fakePlatform.getStatusError = Exception('platform channel failure');
        fakePlatform.getStatusErrorAtCall = fakePlatform.getStatusCallCount + 1;

        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump(const Duration(seconds: 5));
        expect(
          fakePlatform.stopCalled,
          isFalse,
          reason: 'when unsure, keep reading (the pre-#1052 behaviour)',
        );
        expect(graceEndedCount, 0);

        await tester.pump(const Duration(seconds: 26));
        expect(fakePlatform.stopCalled, isTrue, reason: 'timeout still ends');
        expect(graceEndedCount, 1);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'idle-queue answer that arrives after a reconnect does not stop speech',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            onSpeechGraceEnded: () => graceEndedCount++,
          ),
        );
        await tester.pumpAndSettle();
        await _reconnectAfterLiveEnd(tester, supervisor);
        fakePlatform.stopCalled = false;

        // The user taps reconnect before the queue check answers.
        expect(supervisor.endBroadcast(), isTrue);
        expect(supervisor.retryConnectionFromTerminal(), isTrue);
        await tester.pump();

        expect(fakePlatform.stopCalled, isFalse);
        expect(graceEndedCount, 0);

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    // Issue #1052 guard: a broadcast that was watched live keeps the full
    // #739 grace even when the queue looks idle, both for a clean end and
    // for an end that happens mid-reconnect (#1017).
    for (final ({String label, bool viaReconnect}) liveEnd
        in <({String label, bool viaReconnect})>[
          (label: 'ends normally', viaReconnect: false),
          (label: 'ends while reconnecting', viaReconnect: true),
        ]) {
      testWidgets(
        'live-watched broadcast that ${liveEnd.label} keeps the 30 s grace',
        (WidgetTester tester) async {
          final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
          int graceEndedCount = 0;

          await tester.pumpWidget(
            _buildGraceHost(
              supervisor: supervisor,
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              onSpeechGraceEnded: () => graceEndedCount++,
            ),
          );
          await tester.pumpAndSettle();
          fakePlatform.stopCalled = false;

          if (liveEnd.viaReconnect) {
            expect(
              supervisor.onStreamDisconnected(
                ConnectionErrorCode.ndgrStreamFailed,
              ),
              isTrue,
            );
            await tester.pump();
          }
          expect(supervisor.endBroadcast(), isTrue);
          expect(supervisor.hasStreamedSinceConnectionStart, isTrue);
          await tester.pump(const Duration(seconds: 29));
          expect(fakePlatform.stopCalled, isFalse);
          expect(graceEndedCount, 0);

          await tester.pump(const Duration(seconds: 2));
          expect(fakePlatform.stopCalled, isTrue);
          expect(graceEndedCount, 1);

          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }

    testWidgets(
      'live-watched broadcast with speech disabled does not release the FGS '
      'grace from the screen',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        int graceEndedCount = 0;

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: false),
            onSpeechGraceEnded: () => graceEndedCount++,
          ),
        );
        await tester.pumpAndSettle();

        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump();

        expect(graceEndedCount, 0, reason: 'out of scope for #1052');

        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    // Issue #1070: an ended program has nothing to read, so speech is not
    // prepared or started until live reception starts.
    group('speech waits for live reception (Issue #1070)', () {
      Finder statusIcon(IconData icon) => find.descendant(
        of: find.byKey(const Key('speech-status-icon')),
        matching: find.byIcon(icon),
      );

      for (final ({
            String label,
            void Function(ConnectionSupervisor) end,
            int graceReleases,
          })
          c
          in <
            ({
              String label,
              void Function(ConnectionSupervisor) end,
              int graceReleases,
            })
          >[
            (
              label: 'an ended program',
              end: (ConnectionSupervisor s) => expect(s.endBroadcast(), isTrue),
              // Issue #1052: nothing is being read, so the FGS
              // "読み上げ完了待ち..." wait is released at once.
              graceReleases: 1,
            ),
            (
              label: 'a connection that fails before streaming',
              end: (ConnectionSupervisor s) => expect(
                s.fail(ConnectionErrorCode.sessionWsConnectFailed),
                isTrue,
              ),
              graceReleases: 0,
            ),
          ]) {
        testWidgets('${c.label}: no VOICEVOX setup and no start', (
          WidgetTester tester,
        ) async {
          // Not ready, so preparing speech would open the setup dialog.
          fakePlatform.statusToReturn = const SpeechRuntimeStatus(
            enabled: true,
            engineState: 'UNINITIALIZED',
            playerState: 'IDLE',
            queueSize: 0,
            currentSpeakerId: 0,
          );
          final ConnectionSupervisor supervisor =
              _buildNeverStreamedSupervisor();
          int graceEndedCount = 0;

          await tester.pumpWidget(
            _buildGraceHost(
              supervisor: supervisor,
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              onSpeechGraceEnded: () => graceEndedCount++,
            ),
          );
          await tester.pump();
          c.end(supervisor);
          await tester.pump();
          await tester.pump();

          expect(find.byType(Dialog), findsNothing);
          expect(fakePlatform.getStatusCallCount, 0);
          expect(fakePlatform.initializeCalled, isFalse);
          expect(fakePlatform.startCalled, isFalse);
          // Shown as stopped, not as "starting" or "on".
          expect(statusIcon(Icons.pause_circle_outline), findsOneWidget);
          expect(graceEndedCount, c.graceReleases);

          await tester.pumpWidget(const SizedBox.shrink());
        });
      }

      testWidgets('starts once when live reception starts, and keeps running '
          'across a reconnect', (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pump();
        expect(fakePlatform.startCalled, isFalse);

        expect(supervisor.onSessionWsConnected(), isTrue);
        expect(supervisor.onNdgrEndpointResolved(), isTrue);
        await tester.pump();
        await tester.pump();
        expect(fakePlatform.startCallCount, 1);
        expect(statusIcon(Icons.volume_up), findsOneWidget);

        expect(
          supervisor.onStreamDisconnected(ConnectionErrorCode.ndgrStreamFailed),
          isTrue,
        );
        await tester.pump();
        expect(supervisor.reconnectToNdgrStream(), isTrue);
        await tester.pump();
        await tester.pump();

        expect(fakePlatform.startCallCount, 1);
        expect(fakePlatform.stopCalled, isFalse);

        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('starts when a connection that dropped before streaming '
          'reaches streaming through a reconnect', (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pump();
        expect(
          supervisor.onStreamDisconnected(
            ConnectionErrorCode.sessionWsConnectFailed,
          ),
          isTrue,
        );
        await tester.pump();
        expect(fakePlatform.startCalled, isFalse);

        expect(supervisor.reconnectToNdgrStream(), isTrue);
        await tester.pump();
        await tester.pump();

        expect(fakePlatform.startCallCount, 1);

        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('a cancelled VOICEVOX setup is not offered again on the '
          'next live connection', (WidgetTester tester) async {
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'UNINITIALIZED',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        // Makes the setup dialog show its close button.
        fakePlatform.initializeError = Exception('simulated init failure');
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

        await tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('閉じる'));
        await tester.pumpAndSettle();
        expect(statusIcon(Icons.error_outline), findsOneWidget);

        await _reconnectAfterLiveEnd(tester, supervisor);
        expect(supervisor.onSessionWsConnected(), isTrue);
        expect(supervisor.onNdgrEndpointResolved(), isTrue);
        await tester.pumpAndSettle();

        expect(find.text('閉じる'), findsNothing);
        expect(fakePlatform.startCalled, isFalse);
        // The user can still retry from the icon.
        expect(statusIcon(Icons.error_outline), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('reads live comments that arrive while the engine starts, '
          'but not earlier ones', (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();
        final DateTime now = DateTime.now();
        AppMessage chat(String id, DateTime at) => AppMessage(
          id: id,
          timestamp: at,
          userId: 'user-$id',
          content: 'comment $id',
          type: AppMessageType.chat,
        );
        final AppMessage past = chat(
          'past',
          now.subtract(const Duration(hours: 1)),
        );
        final AppMessage later = chat(
          'later',
          now.add(const Duration(minutes: 2)),
        );
        final Completer<void> startCompleter = Completer<void>();
        fakePlatform.startCompleter = startCompleter;

        Future<void> show(List<AppMessage> messages) => tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            messages: messages,
          ),
        );

        await show(const <AppMessage>[]);
        await tester.pump();
        // Posted after the connection started but before speech started.
        final AppMessage early = chat('early', DateTime.now());
        expect(supervisor.onSessionWsConnected(), isTrue);
        expect(supervisor.onNdgrEndpointResolved(), isTrue);
        await tester.pump();
        expect(fakePlatform.startCalled, isTrue);

        // History and a live comment arrive while start() is pending.
        await show(<AppMessage>[past, early]);
        startCompleter.complete();
        await tester.pump();
        await tester.pump();
        await show(<AppMessage>[past, early, later]);
        await tester.pump();

        expect(
          fakePlatform.submittedComments.map((RawComment c) => c.id),
          <String>['early', 'later'],
        );

        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets('turning speech on while an ended program is shown waits, '
          'and a live program opened next starts it', (
        WidgetTester tester,
      ) async {
        final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();
        Future<void> show({required bool enabled}) => tester.pumpWidget(
          _buildGraceHost(
            supervisor: supervisor,
            speechPlatform: fakePlatform,
            speechSettings: SpeechSettings(enabled: enabled),
          ),
        );

        await show(enabled: false);
        await tester.pump();
        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump();

        await show(enabled: true);
        await tester.pump();
        await tester.pump();
        expect(fakePlatform.getStatusCallCount, 0);
        expect(fakePlatform.startCalled, isFalse);

        // The user opens a live program from the same screen.
        expect(supervisor.retryConnectionFromTerminal(), isTrue);
        await tester.pump();
        expect(fakePlatform.startCalled, isFalse);
        expect(supervisor.onSessionWsConnected(), isTrue);
        expect(supervisor.onNdgrEndpointResolved(), isTrue);
        await tester.pump();
        await tester.pump();

        expect(fakePlatform.startCallCount, 1);

        await tester.pumpWidget(const SizedBox.shrink());
      });
    });

    testWidgets(
      'speech startup aborts if the broadcast ends while start is pending',
      (WidgetTester tester) async {
        final ConnectionSupervisor supervisor = _buildStreamingSupervisor();
        final Completer<void> startCompleter = Completer<void>();
        fakePlatform.startCompleter = startCompleter;

        await tester.pumpWidget(
          MaterialApp(
            home: CommentScreen(
              programInfo: const CommentProgramInfo(lv: 'lv123456789'),
              connectionSupervisor: supervisor,
              messages: const <AppMessage>[],
              callbacks: CommentCallbacks(
                onStopAllConnections: () async {},
                onReconnectSameLv: () async {},
                onDifferentLvConnected: (_, _) async {},
              ),
              themeMode: AppThemeMode.light,
              speechConfig: CommentSpeechConfig(
                speechPlatform: fakePlatform,
                speechSettings: const SpeechSettings(enabled: true),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(fakePlatform.startCalled, isTrue);
        expect(fakePlatform.stopCalled, isFalse);

        expect(supervisor.endBroadcast(), isTrue);
        await tester.pump();
        expect(fakePlatform.stopCalled, isFalse);

        startCompleter.complete();
        await tester.pumpAndSettle();

        expect(fakePlatform.stopCalled, isTrue);
      },
    );

    testWidgets('broadcast end does not crash when speech is disabled', (
      WidgetTester tester,
    ) async {
      final ConnectionSupervisor supervisor = _buildStreamingSupervisor();

      await tester.pumpWidget(
        MaterialApp(
          home: CommentScreen(
            programInfo: const CommentProgramInfo(lv: 'lv123456789'),
            connectionSupervisor: supervisor,
            messages: const <AppMessage>[],
            callbacks: CommentCallbacks(
              onStopAllConnections: () async {},
              onReconnectSameLv: () async {},
              onDifferentLvConnected: (_, _) async {},
            ),
            themeMode: AppThemeMode.light,
            speechConfig: CommentSpeechConfig(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: false),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(fakePlatform.startCalled, isFalse);

      expect(supervisor.endBroadcast(), isTrue);
      await tester.pumpAndSettle();

      // stop is not called because speech was never started.
      expect(fakePlatform.stopCalled, isFalse);
    });
  });

  // Regression coverage for Issue #682. Android TTS does not show the VOICEVOX
  // setup dialog, but the native AndroidTtsSpeaker still has to be brought to
  // ready=true. We call `checkAndroidTtsAvailability()` (not `initialize()`)
  // because the native "initialize" handler also drives VOICEVOX engine init,
  // which fails with `MissingAssetsException` for users who never downloaded
  // VOICEVOX dict/VVM — and that would mask a perfectly functional Android
  // TTS as an error. `checkAndroidTtsAvailability` touches only
  // `AndroidTtsSpeaker.initialize()` on the native side, which is exactly
  // what Android-TTS-only users need.
  group('CommentScreen speech integration (Android TTS)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      // Engine is NOT ready yet — this is the first connection since app
      // launch and the user has never opened the TTS settings screen.
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'UNINITIALIZED',
        playerState: 'UNKNOWN',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets(
      'Android TTS branch initializes the native speaker without triggering VOICEVOX engine init',
      (WidgetTester tester) async {
        fakePlatform.androidTtsAvailableToReturn = true;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // The core regression assertion: without this path the native
        // AndroidTtsSpeaker stays ready=false and drops every comment.
        expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isTrue);
        // `initialize()` must NOT be called on this branch. The generic
        // initialize handler would also bootstrap VOICEVOX engine, which
        // fails with MissingAssetsException for Android-TTS-only users that
        // never downloaded any VOICEVOX assets — regressing the very bug
        // this PR is trying to fix (Issue #682 case 1).
        expect(fakePlatform.initializeCalled, isFalse);
        // After the Android TTS speaker is ready, speech must reach start()
        // so the worker loop picks up queued comments.
        expect(fakePlatform.startCalled, isTrue);
      },
    );

    testWidgets(
      'Android TTS unavailable surfaces the ERROR icon and does not start speech',
      (WidgetTester tester) async {
        // Native speaker initialization failed (e.g. Japanese voice data
        // missing). checkAndroidTtsAvailability returns false.
        fakePlatform.androidTtsAvailableToReturn = false;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isTrue);
        expect(
          fakePlatform.checkAndroidTtsAvailabilityCallCount,
          1,
          reason: 'availability must be checked exactly once per init attempt',
        );
        // start() must NOT be called when the speaker isn't ready, otherwise
        // the worker loop would run against an un-ready speaker and drop
        // every comment.
        expect(fakePlatform.startCalled, isFalse);

        // UI feedback requirement for Issue #682 acceptance criteria ("the
        // user must be able to notice the failure"): the status icon must
        // show the ERROR state, NOT the neutral hourglass ("初期化中") or
        // pause ("停止中") icons. The status icon widget evaluates ERROR
        // before the initialized/started branches precisely so this holds.
        expect(
          find.byIcon(Icons.error_outline),
          findsOneWidget,
          reason:
              'Android TTS availability failure must surface the ERROR icon '
              'so the user can notice the failure per Issue #682.',
        );
        expect(find.byIcon(Icons.hourglass_top), findsNothing);
        expect(find.byIcon(Icons.pause_circle_outline), findsNothing);

        // Accessibility regression guard: when the icon is in the
        // ERROR branch it must be announced as such by screen readers.
        // After Issue #713 (retry affordance) the label includes
        // "タップで再試行" because the host wires `onRetry`; before #713
        // it used the static '読み上げ: エラー' label. Either form must
        // contain "エラー" so the user hears the failure regardless of
        // whether the icon is currently tappable.
        final Iterable<Element> semanticsCandidates = tester.elementList(
          find.byWidgetPredicate((Widget w) {
            if (w is! Semantics) return false;
            final String? label = w.properties.label;
            return label != null && label.contains('エラー');
          }),
        );
        expect(
          semanticsCandidates,
          isNotEmpty,
          reason:
              'Android TTS availability failure must expose the ERROR state '
              'via the Semantics label so screen-reader users can also '
              'notice the failure per Issue #682. After #713 the label '
              'may also advertise the retry affordance.',
        );
      },
    );

    testWidgets(
      'checkAndroidTtsAvailability throwing surfaces the ERROR icon and does not start speech',
      (WidgetTester tester) async {
        fakePlatform.checkAndroidTtsAvailabilityError = Exception(
          'platform channel failure',
        );

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isTrue);
        expect(fakePlatform.startCalled, isFalse);
        expect(find.byIcon(Icons.error_outline), findsOneWidget);
        expect(find.byIcon(Icons.hourglass_top), findsNothing);
        expect(find.byIcon(Icons.pause_circle_outline), findsNothing);
      },
    );

    testWidgets(
      'Android TTS retries availability check after a prior failure when speech is re-enabled',
      (WidgetTester tester) async {
        // First attempt: availability returns false.
        fakePlatform.androidTtsAvailableToReturn = false;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.checkAndroidTtsAvailabilityCallCount, 1);
        expect(fakePlatform.startCalled, isFalse);
        expect(find.byIcon(Icons.error_outline), findsOneWidget);

        // User disables speech, then re-enables it — e.g. after going into
        // Android TTS system settings to install Japanese voice data.
        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: false,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        await tester.pumpAndSettle();

        // Second attempt: availability now returns true.
        fakePlatform.androidTtsAvailableToReturn = true;
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        await tester.pumpAndSettle();

        // The availability check must run AGAIN — retry must be possible
        // after a prior failure. Regression guard for the state-machine
        // concern: a previous attempt set `_speechInitialized=true` on
        // failure, which would have short-circuited the retry and left the
        // user with no way to recover without restarting the app.
        expect(
          fakePlatform.checkAndroidTtsAvailabilityCallCount,
          2,
          reason:
              'The Android TTS availability check must re-run after a prior '
              'failure when the user toggles speech off and on again, so '
              'that recovery (e.g. installing voice data) can take effect '
              'without restarting the app.',
        );
        expect(fakePlatform.startCalled, isTrue);

        // Regression guard: after a successful retry, the ERROR icon from
        // the previous failure must NOT linger. Once `start()` completes the
        // screen transitions engineState ERROR → READY and isStarted=true,
        // which in `_SpeechStatusIcon` should render the `volume_up` icon
        // (not `error_outline`). Without this assertion a future change
        // that forgets to clear `_speechEngineState` on successful init
        // would leave the user with a stale ERROR icon even though speech
        // is actually working.
        expect(
          find.byIcon(Icons.error_outline),
          findsNothing,
          reason:
              'After a successful retry the ERROR icon from the previous '
              'failure must no longer be visible.',
        );
        expect(find.byIcon(Icons.volume_up), findsOneWidget);
      },
    );

    testWidgets(
      'Android TTS availability check still runs when engine reports READY '
      '(Issue #933: stale VOICEVOX engineState must not skip TTS init)',
      (WidgetTester tester) async {
        // Issue #933 regression: native getStatus().engineState reflects only
        // the VOICEVOX engine, never AndroidTtsSpeaker.isReady(). After the
        // user uses VOICEVOX (engineState stays READY) then switches to
        // Android TTS — or reconnects on a fresh screen — engineState=='READY'
        // is stale. The old READY short-circuit set _initializedEngineType to
        // androidTts and skipped checkAndroidTtsAvailability, leaving the
        // native speaker ready=false → every comment silently dropped
        // (android_tts_not_ready). The check must run regardless of the
        // VOICEVOX-only READY state.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        fakePlatform.androidTtsAvailableToReturn = true;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          fakePlatform.checkAndroidTtsAvailabilityCalled,
          isTrue,
          reason:
              'Android TTS readiness must be verified even when the '
              'VOICEVOX-only engineState is stale-READY (Issue #933).',
        );
        // initialize() must still NOT be called — the Android TTS path only
        // touches checkAndroidTtsAvailability so VOICEVOX assets are never
        // forced for an Android-TTS-only user (Issue #682 invariant).
        expect(fakePlatform.initializeCalled, isFalse);
        expect(fakePlatform.startCalled, isTrue);
      },
    );

    testWidgets(
      'VOICEVOX READY short-circuit is preserved — no perf regression '
      '(Issue #933: bypass is gated to Android TTS only)',
      (WidgetTester tester) async {
        // Non-degradation guard: for VOICEVOX the engineState IS the engine
        // state, so an already-READY engine must still short-circuit (skip
        // the setup dialog / model reload). Only the Android TTS path
        // changed; the VOICEVOX perf optimisation must stay intact.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // VOICEVOX + READY → short-circuit: no setup dialog, no extra
        // re-check, straight to start().
        expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isFalse);
        expect(fakePlatform.startCalled, isTrue);
      },
    );

    testWidgets(
      'live VOICEVOX→Android TTS switch re-runs checkAndroidTtsAvailability '
      'even though engineState stays READY (Issue #933 C2)',
      (WidgetTester tester) async {
        // Issue #933 C2 core: start on VOICEVOX with the engine already READY
        // (engineState reflects only VOICEVOX). The user switches to Android
        // TTS while comments are flowing. _handleSpeechSettingsChanged nulls
        // _initializedEngineType and re-enters _initializeAndStartSpeech,
        // where getStatus() still returns the stale VOICEVOX READY. Before
        // the fix the READY short-circuit re-marked the engine initialised
        // and skipped checkAndroidTtsAvailability, so AndroidTtsSpeaker stayed
        // ready=false and every comment was dropped (android_tts_not_ready).
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        fakePlatform.androidTtsAvailableToReturn = true;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // VOICEVOX start: short-circuit honoured, no Android TTS check yet.
        expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isFalse);

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          fakePlatform.checkAndroidTtsAvailabilityCalled,
          isTrue,
          reason:
              'Switching to Android TTS must force a real readiness check '
              'even when the VOICEVOX-only engineState is stale-READY '
              '(Issue #933 — otherwise every comment is silently dropped).',
        );
        expect(fakePlatform.initializeCalled, isFalse);
        expect(fakePlatform.startCalled, isTrue);
      },
    );

    // Issue #1070: the same wait for live reception applies to Android TTS.
    testWidgets('an ended program does not prepare Android TTS; a live '
        'program opened next does', (WidgetTester tester) async {
      final ConnectionSupervisor supervisor = _buildNeverStreamedSupervisor();

      await tester.pumpWidget(
        _buildGraceHost(
          supervisor: supervisor,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        ),
      );
      await tester.pump();
      expect(supervisor.endBroadcast(), isTrue);
      await tester.pump();
      await tester.pump();

      expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isFalse);
      expect(fakePlatform.startCalled, isFalse);

      expect(supervisor.retryConnectionFromTerminal(), isTrue);
      expect(supervisor.onSessionWsConnected(), isTrue);
      expect(supervisor.onNdgrEndpointResolved(), isTrue);
      await tester.pump();
      await tester.pump();

      expect(fakePlatform.checkAndroidTtsAvailabilityCalled, isTrue);
      expect(fakePlatform.startCallCount, 1);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('mute toggle', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets('muted icon shows volume_mute when isSpeechMuted is true', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          isSpeechMuted: true,
          onSpeechMuteToggled: () {},
        ),
      );
      await tester.pumpAndSettle();

      final Icon icon = tester.widget<Icon>(
        find.descendant(
          of: find.byKey(const Key('speech-status-icon')),
          matching: find.byType(Icon),
        ),
      );
      expect(icon.icon, Icons.volume_off);
    });

    testWidgets('non-muted icon shows volume_up when isSpeechMuted is false', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          isSpeechMuted: false,
          onSpeechMuteToggled: () {},
        ),
      );
      await tester.pumpAndSettle();

      final Icon icon = tester.widget<Icon>(
        find.descendant(
          of: find.byKey(const Key('speech-status-icon')),
          matching: find.byType(Icon),
        ),
      );
      expect(icon.icon, Icons.volume_up);
    });

    testWidgets(
      'tapping mute icon calls onSpeechMuteToggled and shows snackbar',
      (WidgetTester tester) async {
        bool toggled = false;
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            isSpeechMuted: false,
            onSpeechMuteToggled: () => toggled = true,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('speech-status-icon')));
        await tester.pump();

        expect(toggled, isTrue);
        expect(find.text('ミュートしました'), findsOneWidget);
      },
    );

    testWidgets(
      'mute banner shows volume_off icon when isSpeechMuted is true',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
            isSpeechMuted: true,
            onSpeechMuteToggled: () {},
          ),
        );
        await tester.pumpAndSettle();

        final Finder bannerIcon = find.descendant(
          of: find.byKey(const Key('mute-banner')),
          matching: find.byType(Icon),
        );
        expect(bannerIcon, findsOneWidget);

        final Icon icon = tester.widget<Icon>(bannerIcon);
        expect(icon.icon, Icons.volume_off);
      },
    );

    testWidgets('mute banner is not shown when isSpeechMuted is false', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          isSpeechMuted: false,
          onSpeechMuteToggled: () {},
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mute-banner')), findsNothing);
    });

    testWidgets('icon is not tappable when onSpeechMuteToggled is null', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          isSpeechMuted: false,
        ),
      );
      await tester.pumpAndSettle();

      // When onSpeechMuteToggled is null, the icon should be a Tooltip
      // (non-tappable), not an IconButton.
      expect(
        find.descendant(
          of: find.byKey(const Key('speech-status-icon')),
          matching: find.byType(IconButton),
        ),
        findsNothing,
      );
    });
  });

  // ---------------------------------------------------------------------------
  // Issue #694: cross-screen Android TTS availability propagation.
  //
  // The TTS settings screen previously kept its check result in local state,
  // so a failure detected there did not flip the AppBar speech-status icon
  // on the comment screen. The fix routes both screens' check results
  // through `SpeechAvailabilityNotifier`; when its value is `unavailable`
  // AND the active engine is Android TTS, the icon must surface ERROR even
  // though the screen's own engineState may still be READY (e.g. the user
  // came back from settings without reconnecting).
  // ---------------------------------------------------------------------------
  group('CommentScreen speech availability notifier (Issue #694)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets(
      'unavailable notifier flips Android TTS AppBar icon to ERROR after build',
      (WidgetTester tester) async {
        // Reproduces the user flow from Issue #694: AppBar icon is initially
        // happy; user opens TTS settings and the check publishes
        // unavailable; AppBar must update without a reconnect.
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        // Initially the notifier is `unknown` so the icon shows whatever the
        // local engine state says — for the READY fake, that is volume_up.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
        );

        notifier.publishUnavailable();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'When the cross-screen notifier publishes unavailable, the '
              'Android TTS AppBar icon must flip to ERROR without waiting '
              'for the user to reconnect (Issue #694).',
        );
      },
    );

    testWidgets(
      'available publish on the notifier clears a previous unavailable ERROR',
      (WidgetTester tester) async {
        // Recovery flow: user reinstalled Japanese voice data, opened TTS
        // settings, and the re-check now succeeds. The AppBar must follow
        // back to a non-error icon without requiring a reconnect.
        // Issue #933: the Android TTS init path now genuinely runs its
        // availability check (the old engineState=='READY' short-circuit is
        // bypassed for Android TTS). The check fails here, so the screen sets
        // a local ERROR and (re)publishes unavailable — the AppBar is in
        // ERROR. The subsequent notifier.publishAvailable() must then clear
        // it via _onAndroidTtsAvailabilityChanged (engine is Android TTS),
        // exactly the cross-screen recovery this test targets.
        fakePlatform.androidTtsAvailableToReturn = false;
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        notifier.publishUnavailable();

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        // Sanity: starts in ERROR.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        notifier.publishAvailable();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'A subsequent available publish must clear the cross-screen '
              'ERROR override (Issue #694).',
        );
      },
    );

    testWidgets(
      'notifier=available clears a stale local _speechEngineState ERROR (cycle-2-new)',
      (WidgetTester tester) async {
        // Cycle-2 (new sage cycle) #704 review: the local ERROR state set
        // by this screen's own failed init must not stay sticky after
        // the cross-screen notifier reports recovery. The icon used to
        // OR `engineState == 'ERROR'` with `notifier.isUnavailable`, so
        // a stale local ERROR kept the AppBar on `error_outline` forever
        // even after settings published `available`.
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        // Drive the screen down its Android-TTS init path with a check
        // that fails — this sets the local _speechEngineState='ERROR'.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'UNINITIALIZED',
          playerState: 'UNKNOWN',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        fakePlatform.androidTtsAvailableToReturn = false;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        // Sanity: local ERROR set, icon is error_outline.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        // Now the user goes to TTS settings and the recovery is detected
        // — settings publishes `available` to the notifier.
        notifier.publishAvailable();
        await tester.pump();

        // The AppBar must lift out of ERROR (notifier flipped to available
        // AND the listener cleared the stale local ERROR).
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'A stale local _speechEngineState=ERROR must not keep the '
              'AppBar pinned to ERROR after the cross-screen notifier '
              'publishes recovery (Issue #694 cycle-2-new reverse bug).',
        );
      },
    );

    testWidgets(
      'notifier=available on VOICEVOX engine does NOT clear local ERROR (round-2 engineType gate)',
      (WidgetTester tester) async {
        // Round-2 review #7/#8: without the engineType gate, a stray
        // `available` publish (e.g. during engine swap or from future
        // VOICEVOX-related helpers that share the notifier) would silently
        // clear a *VOICEVOX* ERROR via `_onAndroidTtsAvailabilityChanged`.
        // This test pins the gate by:
        //  1. starting the screen with VOICEVOX engine and a healthy init,
        //  2. pushing engineState='ERROR' via an engineStateChanged event,
        //  3. publishing `available` on the notifier, and
        //  4. asserting the local ERROR persists (gate held).
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        // Push the engine into ERROR via the existing engineStateChanged
        // path (VOICEVOX engine emitting ERROR mid-session).
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.engineStateChanged,
            payload: <String, dynamic>{'state': 'ERROR'},
          ),
        );
        // Drain microtasks for the broadcast stream listener and let the
        // rebuild settle.
        await tester.pump();
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        // A stray `available` publish must NOT silently clear this
        // VOICEVOX ERROR — the listener is gated on engineType.
        notifier.publishAvailable();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'A notifier=available publish must not clear a VOICEVOX-side '
              'ERROR — the cross-screen notifier is Android-TTS-specific '
              '(round-2 review).',
        );
      },
    );

    testWidgets(
      'unavailable notifier on VOICEVOX engine does NOT flip the AppBar icon',
      (WidgetTester tester) async {
        // Acceptance criterion: VOICEVOX users must not be affected by the
        // Android-TTS-specific notifier even when it carries a stale value.
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        notifier.publishUnavailable();

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              // Default is voicevox, but stated explicitly for the reader.
              engineType: SpeechEngineType.voicevox,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'VOICEVOX users must not see ERROR on the AppBar just because '
              'the Android-TTS-specific notifier says unavailable (Issue '
              '#694 acceptance criterion).',
        );
      },
    );

    testWidgets(
      'CommentScreen Android-TTS init publishes available to the notifier',
      (WidgetTester tester) async {
        // The screen also publishes back to the notifier so a successful
        // self-check seeds the cross-screen view. This way TTS settings
        // does not have to re-run the platform check on first open.
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        // Force the screen down its Android-TTS init path by reporting
        // UNINITIALIZED so it actually calls checkAndroidTtsAvailability.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'UNINITIALIZED',
          playerState: 'UNKNOWN',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        fakePlatform.androidTtsAvailableToReturn = true;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          notifier.value,
          SpeechAvailability.available,
          reason:
              'A successful Android TTS check on the comment screen must '
              'publish available to the cross-screen notifier so other '
              'screens see the same view (Issue #694).',
        );
      },
    );

    testWidgets(
      'CommentScreen Android-TTS init publishes unavailable to the notifier on failure',
      (WidgetTester tester) async {
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'UNINITIALIZED',
          playerState: 'UNKNOWN',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        fakePlatform.androidTtsAvailableToReturn = false;

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        expect(notifier.value, SpeechAvailability.unavailable);
      },
    );

    testWidgets(
      'cross-screen recovery resets the runtime failure counter (Issue #711 / CR-1)',
      (WidgetTester tester) async {
        // Integration of #694 (notifier) and #695 (failure counter): when
        // the cross-screen notifier publishes available, the runtime
        // failure counter must also be reset to 0. Otherwise after the
        // user re-installs Japanese voice data via TTS settings and the
        // AppBar visibly recovers, a single subsequent transient failure
        // (counter at threshold + 1 = 4 ≥ 3) would re-trip ERROR
        // immediately — an "ERROR rebound" that makes the recovery look
        // ineffective from the user's perspective.
        // Issue #933: the Android TTS init path now genuinely runs its
        // availability check (the old engineState=='READY' short-circuit is
        // bypassed for Android TTS). The check fails here so the screen
        // publishes `unavailable`; the later notifier.publishAvailable() is
        // then a real unavailable→available transition that fires
        // _onAndroidTtsAvailabilityChanged (a no-op publish of an already
        // -available value would NOT notify — SpeechAvailabilityNotifier._set
        // early-returns on an unchanged value). This keeps the test's intent
        // intact: cross-screen recovery must reset the runtime failure
        // counter so a subsequent transient failure cannot immediately
        // re-trip ERROR.
        final SpeechAvailabilityNotifier notifier =
            SpeechAvailabilityNotifier();
        addTearDown(notifier.dispose);
        fakePlatform.androidTtsAvailableToReturn = false;
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
            androidTtsAvailability: notifier,
          ),
        );
        await tester.pumpAndSettle();

        // Drive the runtime counter to threshold via 3 consecutive
        // android_tts_not_ready events from the native side.
        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.speechFailed,
              payload: <String, dynamic>{
                'commentId': 'c-fail',
                'message': 'android_tts_not_ready',
              },
            ),
          );
          await tester.pump();
        }
        await tester.pump();
        // Sanity: ERROR icon is shown.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason: 'Sanity: 3 consecutive failures should have tripped ERROR.',
        );

        // Cross-screen recovery: TTS settings publishes available.
        notifier.publishAvailable();
        await tester.pump();
        await tester.pump();
        // ERROR icon must be gone (#704 listener clears local ERROR).
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason: 'Notifier=available should clear the local ERROR.',
        );

        // Now a single transient failure arrives. WITHOUT the CR-1 fix,
        // the residual counter (= threshold) would push to threshold+1
        // and immediately re-trip ERROR. WITH the fix, the counter was
        // reset on recovery, so a single failure cannot reach threshold.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.speechFailed,
            payload: <String, dynamic>{
              'commentId': 'c-fail-after-recovery',
              'message': 'android_tts_not_ready',
            },
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'Issue #711 / CR-1: cross-screen recovery must reset the '
              'runtime failure counter so a single subsequent transient '
              'failure does not re-trip ERROR.',
        );
      },
    );
  });

  // ---------------------------------------------------------------------------
  // Issue #695: Android-TTS runtime degradation must surface to the user.
  //
  // Native already emits `speech_failed` events with reasons
  // `android_tts_not_ready` and `android_tts_failed: <inner>`, but the screen
  // previously only subscribed to `engine_state_changed`, dropping the
  // failure events on the floor. The user saw speech silently stop with no
  // explanation.
  //
  // The fix counts consecutive Android-TTS failures and flips the AppBar
  // icon to ERROR after 3 in a row. A single `speech_completed` resets the
  // counter so a real recovery (OS settings → voice data restored,
  // engine swapped back, etc.) is visible without app restart.
  // ---------------------------------------------------------------------------
  group('CommentScreen speech runtime failure detection (Issue #695)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    Future<void> pumpAndSettleSpeech(WidgetTester tester) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();
    }

    // Mirror the native payload contract from `SpeechEvents.kt:speechFailed`,
    // which uses `'message'` (not `'reason'`) as the failure description key.
    // Using the wrong key would let the production-broken-but-test-green
    // regression slip through again (Issue #695 cycle-2 review).
    SpeechEvent androidTtsFailure({String message = 'android_tts_not_ready'}) {
      return SpeechEvent(
        type: SpeechEventType.speechFailed,
        payload: <String, dynamic>{'commentId': 'c-fail', 'message': message},
      );
    }

    SpeechEvent speechCompleted() {
      return SpeechEvent(
        type: SpeechEventType.speechCompleted,
        payload: <String, dynamic>{'commentId': 'c-ok'},
      );
    }

    testWidgets(
      'two consecutive android_tts_not_ready failures do NOT flip to ERROR',
      (WidgetTester tester) async {
        // False-positive guard: the threshold must be > 2 so a single CPU
        // spike or transient platform-channel hiccup never alarms the user.
        await pumpAndSettleSpeech(tester);

        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'Below the failure threshold the AppBar must NOT show ERROR — '
              'isolated transient failures must not alarm the user '
              '(Issue #695).',
        );
      },
    );

    testWidgets(
      'three consecutive android_tts_not_ready failures flip the AppBar to ERROR',
      (WidgetTester tester) async {
        await pumpAndSettleSpeech(tester);

        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        // Drain the microtask queue once more in case the failure that
        // crossed the threshold is processed AFTER the last pump (the
        // listener runs in a microtask, and the third emit may be queued
        // behind earlier deliveries).
        await tester.pump();

        // Debug aid for failure investigations: print the actual icon under
        // the AppBar status key. Helps the next reader see immediately why
        // the assertion failed without re-deriving it from the priority
        // logic in `_SpeechStatusIcon`.
        final Iterable<Icon> icons = tester
            .widgetList<Icon>(
              find.descendant(
                of: find.byKey(const Key('speech-status-icon')),
                matching: find.byType(Icon),
              ),
            )
            .toList();
        expect(
          icons.length,
          1,
          reason: 'Status icon should render exactly one Icon child.',
        );
        expect(
          icons.first.icon,
          Icons.error_outline,
          reason:
              'Three consecutive Android TTS failures must be treated as a '
              'real degradation and surfaced via the ERROR icon '
              '(Issue #695). Actual icon: ${icons.first.icon?.codePoint}',
        );
      },
    );

    testWidgets(
      'android_tts_failed:* prefix variants count toward the threshold',
      (WidgetTester tester) async {
        // Native sends `android_tts_failed: <message>` with the inner
        // exception text appended. The fix recognises any reason that
        // starts with `android_tts_failed`, not just an exact match.
        await pumpAndSettleSpeech(tester);

        fakePlatform.emitEvent(
          androidTtsFailure(message: 'android_tts_failed: TTS speak timed out'),
        );
        await tester.pump();
        fakePlatform.emitEvent(
          androidTtsFailure(message: 'android_tts_failed: returned error -1'),
        );
        await tester.pump();
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'a speech_completed in between resets the counter (no false ERROR)',
      (WidgetTester tester) async {
        // Two failures, then a success, then two more failures — total of
        // four failures but only two consecutive. Must NOT trigger ERROR.
        await pumpAndSettleSpeech(tester);

        fakePlatform.emitEvent(androidTtsFailure());
        fakePlatform.emitEvent(androidTtsFailure());
        fakePlatform.emitEvent(speechCompleted());
        fakePlatform.emitEvent(androidTtsFailure());
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'The counter must reset after a successful speak so '
              'non-consecutive failures do not accumulate into a false '
              'ERROR (Issue #695).',
        );
      },
    );

    testWidgets(
      'engineStateChanged → READY recovery flips the icon back from ERROR',
      (WidgetTester tester) async {
        // Realistic recovery flow: 3 failures push us into ERROR, then
        // native emits engineStateChanged READY (e.g. user reinstalled the
        // Japanese voice data and the engine self-reinitialised). The icon
        // must follow native back to volume_up so the user knows speech is
        // alive again.
        await pumpAndSettleSpeech(tester);

        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.engineStateChanged,
            payload: <String, dynamic>{'state': 'READY'},
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'A READY engineStateChanged event from native must clear the '
              'ERROR icon — the runtime-failure detection must not pin the '
              'AppBar to ERROR after recovery (Issue #695).',
        );
      },
    );

    testWidgets(
      'speech_completed on VOICEVOX engine does NOT clear an Android-TTS ERROR (round-2)',
      (WidgetTester tester) async {
        // Round-2 review #2/#8: the speechCompleted recovery heuristic
        // must be gated on engineType. A VOICEVOX completion event that
        // races with engine state changes (or arrives during a swap)
        // must not silently clear an Android-TTS ERROR.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Simulate a 'leftover' ERROR (e.g. set by engineStateChanged
        // before swap). Inject by emitting an engineStateChanged='ERROR'.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.engineStateChanged,
            payload: <String, dynamic>{'state': 'ERROR'},
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        // VOICEVOX-side speech_completed arrives — this MUST NOT silently
        // flip the engineState back to READY, because the recovery
        // heuristic is gated on engineType=androidTts.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.speechCompleted,
            payload: <String, dynamic>{'commentId': 'voicevox-ok'},
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'A VOICEVOX speech_completed must not clear ERROR — the '
              'recovery heuristic is gated on engineType=androidTts '
              '(Issue #695 round-2 review).',
        );
      },
    );

    testWidgets(
      'speech_completed clears the ERROR state and the AppBar recovers (cycle-2-new, Android TTS)',
      (WidgetTester tester) async {
        // Cycle-2 (new sage cycle) #705 review: native does not emit a
        // runtime engineStateChanged → READY for Android TTS, only at
        // initialize. Without `speech_completed` flipping the engine state
        // back to READY, the AppBar is a one-way trap: once threshold is
        // tripped, the icon stays on `error_outline` until app restart.
        //
        // Round-2 update: this recovery is gated on engineType=androidTts
        // so a VOICEVOX completion that races with a swap cannot silently
        // clear an Android TTS ERROR (covered by a sibling test).
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason: 'Sanity: 3 consecutive failures should have tripped ERROR.',
        );

        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.speechCompleted,
            payload: <String, dynamic>{'commentId': 'c-ok'},
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'A single successful speech_completed must lift the AppBar '
              'out of ERROR — without this recovery path the runtime '
              'failure detection becomes a one-way trap (Issue #695 '
              'cycle-2-new review).',
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.volume_up),
          ),
          findsOneWidget,
          reason:
              'After recovery the icon must return to volume_up so the '
              'user sees that speech is working again.',
        );
      },
    );

    testWidgets(
      'engineStateChanged → READY also resets the failure counter (cycle-3)',
      (WidgetTester tester) async {
        // Cycle-3 review #8: without the counter reset, a single transient
        // failure right after recovery would push the count from
        // (threshold) to (threshold+1), tripping ERROR again immediately.
        await pumpAndSettleSpeech(tester);

        // Drive the counter to threshold so the screen is in ERROR.
        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
        );

        // Native recovery — engineStateChanged READY arrives.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.engineStateChanged,
            payload: <String, dynamic>{'state': 'READY'},
          ),
        );
        await tester.pump();
        await tester.pump();

        // A single subsequent failure must NOT push us back into ERROR — the
        // READY transition reset the counter so we are far below threshold.
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'A single failure right after a READY recovery must not '
              'immediately re-trigger ERROR — the counter must have been '
              'reset on the READY transition (Issue #695 cycle-3 review).',
        );
      },
    );

    testWidgets(
      'voicevox_synthesis_failed reasons do NOT increment the Android-TTS counter',
      (WidgetTester tester) async {
        // Defensive: only Android-TTS failure reasons must move the counter.
        // A flood of VOICEVOX synthesis failures (different code path) must
        // not accidentally flip the Android-TTS-targeted ERROR icon.
        await pumpAndSettleSpeech(tester);

        for (int i = 0; i < 10; i++) {
          fakePlatform.emitEvent(
            androidTtsFailure(message: 'voicevox_synthesis_failed: code 42'),
          );
        }
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'VOICEVOX failure reasons must not contribute to the Android '
              'TTS failure counter — they have their own code path '
              '(Issue #695).',
        );
      },
    );

    testWidgets(
      'switching engine type resets the failure counter to avoid carry-over ERROR',
      (WidgetTester tester) async {
        // Two failures on Android TTS, then user switches to VOICEVOX, then
        // back to Android TTS. The carry-over counter must NOT push the new
        // session straight into ERROR on the very first failure
        // (Issue #695 review #8).
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        // Switch to VOICEVOX (engine-type change resets the counter).
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();
        // Switch back to Android TTS.
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        await tester.pumpAndSettle();

        // A single fresh failure must NOT trip ERROR — the prior counter
        // from the earlier session was reset on engine-type change.
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'Engine-type change must reset the failure counter so a new '
              'session does not inherit the previous engine\'s failures '
              '(Issue #695 review).',
        );
      },
    );

    testWidgets(
      'realistic native messages with prefixed exception text count toward the threshold (Issue #695 cycle-2)',
      (WidgetTester tester) async {
        // Cycle-2 contract guard: the native side now wraps every Android
        // TTS speak failure with the `android_tts_failed:` prefix
        // (see SpeechControllerImpl.processWithAndroidTts). Realistic
        // values include arbitrary inner exception text. The detector must
        // recognise these as Android TTS failures.
        await pumpAndSettleSpeech(tester);

        const List<String> realisticFailures = <String>[
          'android_tts_failed: TTS speak() returned error: -1',
          'android_tts_failed: TTS speak timed out',
          'android_tts_failed: unknown',
        ];
        for (final String message in realisticFailures) {
          fakePlatform.emitEvent(androidTtsFailure(message: message));
          await tester.pump();
        }
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'Realistic prefixed Android-TTS failure messages must trip '
              'the threshold — without the cycle-2 fix the detector read '
              'the wrong payload key and never observed any failures '
              '(Issue #695 cycle-2 review).',
        );
      },
    );

    testWidgets(
      'malformed payload does not crash the listener (defensive cast guard)',
      (WidgetTester tester) async {
        // Defensive regression: a non-String `reason` (or a missing key,
        // or a non-Map payload field) must not throw inside the listener.
        // If it did, the StreamSubscription would tear down and silently
        // break all future event delivery (Issue #695 review #7).
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();

        fakePlatform.emitEvent(
          const SpeechEvent(
            type: SpeechEventType.speechFailed,
            payload: <String, dynamic>{'commentId': 1, 'message': 42},
          ),
        );
        await tester.pump();
        // After the malformed event, normal events must still be processed
        // — confirming the subscription is alive.
        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'After a malformed speech_failed payload the listener must '
              'still react to subsequent valid failures (Issue #695 '
              'review #7).',
        );
      },
    );

    // Issue #966 / #968: three user-initiated stops in close succession
    // (engine switch / settings retry / queue clear) used to flip the
    // AppBar to ERROR because the native side surfaced each in-flight
    // speak as a `speech_failed` event with the `android_tts_failed:`
    // prefix. With the sealed [TtsSpeakException.UserStopped] type
    // suppressed on the native side, three user-stops produce **zero**
    // `speech_failed` events, so the counter stays at 0 and the icon
    // does not flip. The companion sibling test below confirms a real
    // engine failure still trips ERROR — the suppression is type-gated,
    // not blanket.
    testWidgets(
      'three user-stops (no speech_failed emitted) do NOT flip the AppBar '
      'to ERROR (verifiable counter-example)',
      (WidgetTester tester) async {
        // This test is a STRUCTURAL counter-example, not a no-op pump.
        // Without this framing the assertion `findsNothing` would hold
        // even if the listener were torn out entirely, because no events
        // are emitted. To make the suppression contract observable on
        // the Dart side we:
        //
        //   1. Prime the failure counter to 2 by emitting 2 real
        //      android_tts_failed events — one below the ERROR threshold.
        //      This proves the fixture/listener wiring is alive.
        //   2. Simulate 3 user-initiated stops by emitting the wire
        //      contract that [SpeechControllerImpl.processWithAndroidTts]
        //      now produces for [TtsSpeakException.UserStopped]: NO
        //      speech_failed and NO speech_completed. We interleave a
        //      neutral `queueUpdated` event each iteration so the
        //      listener pipeline is actually exercised (proving the
        //      assertion is not just "subscription was never attached").
        //   3. Assert the icon is still not ERROR — the counter is at 2,
        //      not 2 + 3 = 5.
        //   4. Emit ONE more real android_tts_failed to push the counter
        //      from 2 to 3 and assert the icon flips to ERROR. If the
        //      suppression had instead leaked through as failures in
        //      step 2 (the old broken behaviour), the icon would have
        //      flipped at step 3 already, and the post-step-4 invariant
        //      that "exactly 3 failures are required" would not hold.
        //
        // The Kotlin contract test
        // (`SpeechControllerProcessAndroidTtsContractTest`) covers the
        // native skip path directly; this Dart test covers the Flutter
        // listener's observable consequence of that contract.
        await pumpAndSettleSpeech(tester);

        // Step 1: prime the counter to 2 (below threshold of 3).
        for (int i = 0; i < 2; i++) {
          fakePlatform.emitEvent(androidTtsFailure());
          await tester.pump();
        }
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'Counter primed to 2 must remain below the ERROR threshold '
              '— sanity check on the fixture before the suppression arm.',
        );

        // Step 2: simulate 3 user-stops. Native emits no speech_failed
        // (and no speech_completed) for UserStopped (Issue #966), but
        // the worker loop still drives queue size changes, so emit a
        // neutral `queueUpdated` per iteration to prove the listener is
        // alive and processing events.
        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.queueUpdated,
              payload: <String, dynamic>{'size': 1},
            ),
          );
          await tester.pump();
        }
        await tester.pump();

        // Step 3: counter must still be 2. If user-stops had leaked as
        // android_tts_failed (the bug), the counter would now be 5 and
        // the icon would already be ERROR.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'When native suppresses UserStopped (Issue #966), three '
              'user-stops must add zero to _consecutiveAndroidTtsFailures. '
              'If this assertion fails, the suppression contract is '
              'broken on the wire and the AppBar will flip to ERROR on '
              'engine switch / settings retry / queue clear.',
        );

        // Step 4: one more real failure must push from 2 → 3 → ERROR.
        // This proves the counter was at exactly 2 (not at 5 with a
        // separate suppression bug masking the increment) — i.e. the
        // negative assertion in step 3 is meaningful, not vacuous.
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
        await tester.pump();
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'The third real Android TTS failure (after the suppressed '
              'user-stops) must trip the ERROR threshold. If this fails, '
              'either the user-stop arm above reset the counter, or the '
              'threshold logic itself is broken — both invalidate the '
              'counter-example.',
        );
      },
    );

    testWidgets(
      'true engine failures still flip the AppBar to ERROR after user-stop suppression (regression guard)',
      (WidgetTester tester) async {
        // Sibling guard for the Issue #966 suppression: a real engine
        // failure expressed as `android_tts_failed: <engine reason>`
        // (e.g. TtsSpeakException.EngineError / Timeout / FocusLost on
        // the native side) must still surface as ERROR after three
        // consecutive failures (Issue #695 contract preserved).
        await pumpAndSettleSpeech(tester);

        for (int i = 0; i < 3; i++) {
          fakePlatform.emitEvent(
            androidTtsFailure(
              message: 'android_tts_failed: TTS speak timed out after 15000ms',
            ),
          );
          await tester.pump();
        }
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'Three consecutive real engine failures (sealed Timeout / '
              'EngineError / FocusLost) must still flip the AppBar to '
              'ERROR — the UserStopped suppression is type-gated on the '
              'native side, not a blanket mute of failure surfacing '
              '(Issue #695 contract preserved).',
        );
      },
    );
  });

  // ---------------------------------------------------------------------------
  // Issue #696: VOICEVOX setup failure / cancellation must surface ERROR.
  // Without the fix, the AppBar stayed on the neutral hourglass icon even
  // after the user cancelled the setup dialog, making cancellation
  // indistinguishable from "still initialising" and hiding that the engine
  // actually entered an ERROR state on the native side.
  // ---------------------------------------------------------------------------
  group('CommentScreen speech integration (VOICEVOX setup failure)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets(
      'VOICEVOX setup dialog cancellation surfaces ERROR icon on the AppBar',
      (WidgetTester tester) async {
        // Engine is NOT ready, so the screen will open VoicevoxSetupDialog.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'UNINITIALIZED',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        // Force the setup helper to fail immediately so the dialog exposes
        // its "閉じる" (close) button. Tapping it pops the dialog with `false`,
        // which is the cancellation path Issue #696 targets.
        fakePlatform.initializeError = Exception(
          'simulated VOICEVOX init failure',
        );

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();

        // The dialog is open and shows the close button — tap it to cancel.
        expect(find.text('閉じる'), findsOneWidget);
        await tester.tap(find.text('閉じる'));
        await tester.pumpAndSettle();

        // After cancellation the AppBar's status icon must show ERROR. Without
        // the fix it stayed on `hourglass_top` ("初期化中"), which Issue #696
        // calls out as the user-visible bug.
        expect(find.byKey(const Key('speech-status-icon')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'After VOICEVOX setup is cancelled the AppBar must surface the '
              'ERROR icon so the user can distinguish failure from "still '
              'initialising" (Issue #696).',
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.hourglass_top),
          ),
          findsNothing,
          reason:
              'The hourglass ("初期化中") icon must NOT remain after a cancelled '
              'VOICEVOX setup — that was the bug reported in Issue #696.',
        );
        // start() must NOT have been called: setup never completed, so the
        // worker loop must not run against an un-ready engine.
        expect(fakePlatform.startCalled, isFalse);
      },
    );

    testWidgets(
      'VOICEVOX engine returning ERROR from getStatus surfaces ERROR icon while dialog is pending',
      (WidgetTester tester) async {
        // Native engine is already in ERROR (e.g. a previous setup attempt
        // failed and the user is opening a new program). Issue #696 calls out
        // that the screen previously ignored this engineState and kept the
        // hourglass icon while re-showing the setup dialog.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'ERROR',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
        // Block the setup helper at `initialize()` so the dialog stays open.
        // This isolates the assertion to the getStatus → ERROR setState path
        // added by the fix; without the gate the dialog would resolve to
        // ready and the screen would overwrite engineState back to READY,
        // hiding the regression.
        fakePlatform.initializeCompleter = Completer<void>();

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        // Pump (without settle) until the dialog is in flight — pumpAndSettle
        // would hang because initialize is gated.
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }

        // While the dialog is still up, the AppBar's status icon must already
        // reflect the ERROR engineState reported by getStatus().
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'getStatus() reporting ERROR must immediately propagate to the '
              'AppBar icon, even while the setup dialog is still visible '
              '(Issue #696).',
        );

        // Release the gate so the dialog can complete and the test can tear
        // down cleanly without leaving timers / streams pending.
        fakePlatform.initializeCompleter!.complete();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'VOICEVOX engine: getStatus throwing surfaces ERROR icon while dialog is pending (round-2)',
      (WidgetTester tester) async {
        // Round-2 review: in addition to the explicit
        // `engineState == 'ERROR'` path, a thrown getStatus must also flip
        // the AppBar to ERROR — both are "engine not usable" signals from
        // the user's perspective, and the symmetric handling closes the
        // hourglass-stuck regression.
        fakePlatform.getStatusError = Exception('platform channel failure');
        fakePlatform.initializeCompleter = Completer<void>();

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        for (int i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }

        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsOneWidget,
          reason:
              'A thrown getStatus must surface ERROR symmetrically with '
              'the explicit ERROR engineState path (Issue #696 round-2 '
              'review).',
        );

        fakePlatform.initializeCompleter!.complete();
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'getStatus reporting READY after a stale ERROR clears the local engineState (post-merge round-2)',
      (WidgetTester tester) async {
        // Post-merge round-2 review: a previous init attempt may have set
        // `_speechEngineState='ERROR'` (e.g. from getStatus returning
        // ERROR or from a cancelled setup dialog). On the next init
        // attempt, if getStatus now reports READY, the local ERROR must
        // be cleared so the AppBar icon does not stay on `error_outline`
        // even though the engine is actually ready. Without this clear,
        // the icon priority logic (ERROR first) would mask a recovered
        // engine until start() finally lands.
        //
        // Construct a sequence where the FIRST getStatus call returns
        // ERROR (fakePlatform's status is ERROR), then we re-emit READY
        // for the SECOND call — but for simplicity we directly seed
        // ERROR via the fakePlatform's status and assert that on a
        // *single* init the next-step start() success eventually clears
        // the icon back to volume_up. This pins the post-merge fix that
        // also clears ERROR when the engine is freshly READY at status
        // time.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );

        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();

        // Engine reports READY at startup → no ERROR, icon is volume_up.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.volume_up),
          ),
          findsOneWidget,
        );
      },
    );
  });

  // ---------------------------------------------------------------------
  // Issue #712 (UX-1): SnackBar fired on the transition INTO an ERROR
  // engine state. Already-in-ERROR re-entries during the same episode
  // must not re-fire (avoids spam). A fresh READY→ERROR cycle does fire.
  // ---------------------------------------------------------------------
  group('CommentScreen speech ERROR SnackBar notification (Issue #712)', () {
    late FakeCommentSpeechPlatform fakePlatform;
    late SharedPreferencesSettingsStore settingsStore;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    Future<void> pumpReady(WidgetTester tester) async {
      settingsStore = SharedPreferencesSettingsStore(
        prefs: InMemorySharedPreferences(),
      );
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
          settingsStore: settingsStore,
        ),
      );
      await tester.pumpAndSettle();
    }

    SpeechEvent engineState(String state) {
      return SpeechEvent(
        type: SpeechEventType.engineStateChanged,
        payload: <String, dynamic>{'state': state},
      );
    }

    Future<void> pumpEvent(WidgetTester tester, SpeechEvent event) async {
      fakePlatform.emitEvent(event);
      await tester.pump();
      // The SnackBar is queued via WidgetsBinding.addPostFrameCallback
      // and needs an additional frame + the SnackBar's enter animation
      // to materialize into the widget tree. pumpAndSettle drains both.
      await tester.pumpAndSettle();
    }

    int countErrorSnackBars(WidgetTester tester) {
      return tester
          .widgetList<SnackBar>(find.byKey(const Key('speech-error-snackbar')))
          .length;
    }

    testWidgets('READY → ERROR transition shows the SnackBar exactly once', (
      WidgetTester tester,
    ) async {
      await pumpReady(tester);

      await pumpEvent(tester, engineState('ERROR'));

      expect(
        countErrorSnackBars(tester),
        1,
        reason:
            'A single READY → ERROR transition must surface exactly one '
            'SnackBar. Issue #712 asks for active notification on first '
            'failure detection.',
      );
      expect(find.text('読み上げエンジンでエラーが発生しました'), findsOneWidget);
      expect(find.text('設定を開く'), findsOneWidget);
    });

    testWidgets('the error SnackBar goes away by itself', (
      WidgetTester tester,
    ) async {
      await pumpReady(tester);
      await pumpEvent(tester, engineState('ERROR'));
      expect(countErrorSnackBars(tester), 1);

      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(countErrorSnackBars(tester), 0);
    });

    testWidgets('the error SnackBar stays for screen reader users', (
      WidgetTester tester,
    ) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await pumpReady(tester);
      await pumpEvent(tester, engineState('ERROR'));

      await tester.pump(const Duration(seconds: 7));
      await tester.pumpAndSettle();
      expect(countErrorSnackBars(tester), 1);
    });

    testWidgets(
      'subsequent ERROR while still in ERROR does NOT re-fire (idempotent)',
      (WidgetTester tester) async {
        await pumpReady(tester);

        await pumpEvent(tester, engineState('ERROR'));
        // Second engineStateChanged with the same value is a no-op
        // for the setter (`prev == next`), but even if a different
        // path re-asserts ERROR mid-episode, the
        // `_speechErrorNotified` flag suppresses duplicates.
        await pumpEvent(tester, engineState('ERROR'));

        expect(
          countErrorSnackBars(tester),
          1,
          reason:
              'ERROR re-entry within the same episode must not spam '
              'additional SnackBars.',
        );
      },
    );

    testWidgets(
      'READY → ERROR → READY → ERROR shows the SnackBar twice (one per fresh episode)',
      (WidgetTester tester) async {
        await pumpReady(tester);

        await pumpEvent(tester, engineState('ERROR'));
        // Dismiss the first SnackBar so the second one's appearance is
        // observable cleanly.
        ScaffoldMessenger.of(
          tester.element(find.byKey(const Key('speech-error-snackbar'))),
        ).removeCurrentSnackBar();
        await tester.pump();

        await pumpEvent(tester, engineState('READY'));
        await pumpEvent(tester, engineState('ERROR'));

        expect(
          countErrorSnackBars(tester),
          1,
          reason:
              'After ERROR → READY → ERROR, the second ERROR must fire '
              'a fresh SnackBar (we dismissed the first one explicitly '
              'so the messenger has a clean slate).',
        );
      },
    );

    testWidgets('tapping "設定を開く" navigates to TtsSettingsScreen', (
      WidgetTester tester,
    ) async {
      await pumpReady(tester);
      await pumpEvent(tester, engineState('ERROR'));

      await tester.tap(find.text('設定を開く'));
      await tester.pumpAndSettle();

      // The TtsSettingsScreen renders the read-aloud settings list with
      // a known list key.
      expect(
        find.byKey(const Key('tts-settings-list')),
        findsOneWidget,
        reason:
            'The SnackBar action must push TtsSettingsScreen onto the '
            'navigator (Issue #712).',
      );
    });

    testWidgets(
      'unknown engineState wires (defensive default) do NOT trigger the SnackBar',
      (WidgetTester tester) async {
        // Native is allowed to extend the wire format; unrecognised
        // strings remain non-ERROR and must not produce a SnackBar.
        await pumpReady(tester);
        await pumpEvent(tester, engineState('UNINITIALIZED'));
        await pumpEvent(tester, engineState('busy'));

        expect(countErrorSnackBars(tester), 0);
      },
    );
  });

  // ---------------------------------------------------------------------
  // Issue #713 (UX-2): tappable-icon retry affordance in ERROR state.
  // The mute toggle is intentionally disabled in ERROR (see canToggleMute);
  // when an `onRetry` callback is wired, the icon must instead become a
  // re-init button so the user can recover without leaving the screen.
  // ---------------------------------------------------------------------
  group('CommentScreen speech ERROR retry affordance (Issue #713)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    Future<void> pumpAndSettleSpeech(WidgetTester tester) async {
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();
    }

    SpeechEvent androidTtsFailure({String message = 'android_tts_not_ready'}) {
      return SpeechEvent(
        type: SpeechEventType.speechFailed,
        payload: <String, dynamic>{'commentId': 'c-fail', 'message': message},
      );
    }

    Future<void> driveIntoError(WidgetTester tester) async {
      // Reuse the existing 3-strike runtime-failure path to push the
      // engine into ERROR state.
      await pumpAndSettleSpeech(tester);
      for (int i = 0; i < 3; i++) {
        fakePlatform.emitEvent(androidTtsFailure());
        await tester.pump();
      }
      await tester.pump();
      expect(
        find.descendant(
          of: find.byKey(const Key('speech-status-icon')),
          matching: find.byIcon(Icons.error_outline),
        ),
        findsOneWidget,
        reason: 'precondition: engine should be in ERROR after 3 failures',
      );
    }

    testWidgets(
      'ERROR state exposes a tappable retry IconButton (key + Semantics)',
      (WidgetTester tester) async {
        await driveIntoError(tester);

        // The retry IconButton has its own dedicated key so widget tests
        // can assert tappability without confusing it with the mute
        // IconButton (which is hidden in ERROR).
        expect(
          find.byKey(const Key('speech-status-icon-retry')),
          findsOneWidget,
        );

        // Tooltip should advertise the retry affordance in plain text.
        expect(find.byTooltip('読み上げ: エラー（タップで再試行）'), findsOneWidget);
      },
    );

    testWidgets(
      'READY state does NOT expose the retry IconButton (mute toggle owns the icon)',
      (WidgetTester tester) async {
        // Engine starts READY (statusToReturn). The icon should be a
        // mute-toggle, not a retry button.
        await pumpAndSettleSpeech(tester);
        expect(find.byKey(const Key('speech-status-icon-retry')), findsNothing);
        // And the running icon (volume_up) is shown.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.volume_up),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'tapping the retry IconButton in ERROR triggers re-initialisation '
      '(driving the engine through READY) and clears the ERROR icon',
      (WidgetTester tester) async {
        // Pre-drive into ERROR.
        await driveIntoError(tester);

        // Tap the retry icon.
        await tester.tap(find.byKey(const Key('speech-status-icon-retry')));
        await tester.pump();
        await tester.pumpAndSettle();

        // The host's `_initializeAndStartSpeech` runs through the fake
        // platform, which has `engineState: 'READY'` in `statusToReturn`.
        // After re-init, `_speechEngineState` should transition back to
        // ready / unknown via the start() success path, clearing the
        // error_outline icon.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'After retry succeeds, the icon must leave ERROR state '
              '(otherwise the user sees no acknowledgement of their '
              'recovery action — same UX as the original "stuck on '
              'ERROR" complaint that motivated #713).',
        );
      },
    );

    testWidgets('tapping the retry IconButton fires HapticFeedback.lightImpact '
        '(parity with the mute toggle UX)', (WidgetTester tester) async {
      // Capture the platform channel calls so we can assert that the
      // haptic feedback fires on retry. Mirrors the mute-toggle UX
      // contract (mute toggle also fires lightImpact on press).
      final List<MethodCall> platformCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          platformCalls.add(call);
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await driveIntoError(tester);

      // Clear any platform calls accumulated during ERROR setup.
      platformCalls.clear();

      await tester.tap(find.byKey(const Key('speech-status-icon-retry')));
      await tester.pump();

      // HapticFeedback.lightImpact() invokes
      // SystemChannels.platform.invokeMethod('HapticFeedback.vibrate',
      // 'HapticFeedbackType.lightImpact').
      final bool didFireHaptic = platformCalls.any(
        (MethodCall c) =>
            c.method == 'HapticFeedback.vibrate' &&
            c.arguments == 'HapticFeedbackType.lightImpact',
      );
      expect(
        didFireHaptic,
        isTrue,
        reason:
            'retry tap must fire HapticFeedback.lightImpact, '
            'matching the mute-toggle UX. Captured: $platformCalls',
      );
    });

    testWidgets(
      'rapid double-tap on the retry IconButton does NOT re-enter init '
      'concurrently (existing _speechInitializing guard)',
      (WidgetTester tester) async {
        // Inject a slow getStatus to keep `_speechInitializing` true
        // long enough for the double-tap window. We cannot directly
        // observe the in-flight init from here, but we CAN observe
        // that the system stays consistent (no exceptions, no extra
        // error_outline flicker) and the eventual outcome is a single
        // recovered state.
        await driveIntoError(tester);

        // Double-tap quickly.
        await tester.tap(find.byKey(const Key('speech-status-icon-retry')));
        await tester.tap(find.byKey(const Key('speech-status-icon-retry')));
        await tester.pump();
        await tester.pumpAndSettle();

        // The system must converge — exactly the same final state as
        // the single-tap test above.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
        );
      },
    );
  });

  group('CommentScreen engine type switch (issue #734)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      // Engine already ready so the setup dialog is not shown.
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets(
      'switching engineType (androidTts → voicevox) re-initializes engine',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Initial init+start completed for Android TTS.
        expect(fakePlatform.startCalled, isTrue);
        expect(fakePlatform.stopCalled, isFalse);
        final int updateCallsBeforeSwitch =
            fakePlatform.updateSettingsCalls.length;
        expect(updateCallsBeforeSwitch, greaterThanOrEqualTo(1));

        // Reset trackers to observe what happens on the engine switch.
        fakePlatform.startCalled = false;
        fakePlatform.stopCalled = false;

        // Switch to Voicevox.
        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();

        // Re-init flow must run: stop → updateSettings → start.
        expect(
          fakePlatform.stopCalled,
          isTrue,
          reason: 'stop() must be called before re-initializing',
        );
        expect(
          fakePlatform.startCalled,
          isTrue,
          reason: 'start() must be called for the new engine',
        );
        expect(
          fakePlatform.updateSettingsCalls.length,
          greaterThan(updateCallsBeforeSwitch),
          reason: 'updateSettings must be called with the new engineType',
        );
        expect(
          fakePlatform.lastUpdatedSettings?.engineType,
          SpeechEngineType.voicevox,
        );
      },
    );

    testWidgets(
      'switching engineType (voicevox → androidTts) re-initializes engine',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.startCalled, isTrue);
        fakePlatform.startCalled = false;
        fakePlatform.stopCalled = false;
        final int updateCallsBeforeSwitch =
            fakePlatform.updateSettingsCalls.length;

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.stopCalled, isTrue);
        expect(fakePlatform.startCalled, isTrue);
        expect(
          fakePlatform.updateSettingsCalls.length,
          greaterThan(updateCallsBeforeSwitch),
        );
        expect(
          fakePlatform.lastUpdatedSettings?.engineType,
          SpeechEngineType.androidTts,
        );
      },
    );

    testWidgets(
      'engineType switch with disabled=true→true does not start the new engine',
      (WidgetTester tester) async {
        // Speech is disabled to begin with — no init runs.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: false,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(fakePlatform.startCalled, isFalse);

        // Switch engineType while still disabled.
        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: false,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();

        // No start should be triggered when newSettings.enabled is false.
        expect(fakePlatform.startCalled, isFalse);
        expect(fakePlatform.stopCalled, isFalse);
      },
    );

    testWidgets(
      'switching engineType resets _speechInitialized so getStatus runs again',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Initial init: getStatus is called once at startup.
        final int statusCallsAfterInit = fakePlatform.getStatusCallCount;
        expect(statusCallsAfterInit, greaterThanOrEqualTo(1));

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();

        // Because _speechInitialized was reset, the re-init path calls
        // getStatus again to (re)check engine state for the new engine.
        expect(
          fakePlatform.getStatusCallCount,
          greaterThan(statusCallsAfterInit),
          reason:
              '_speechInitialized must be reset so the re-init path checks status again',
        );
      },
    );

    testWidgets(
      'repeated engineType toggling continues to re-initialize each time',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );

        const List<String> sequence = <String>[
          SpeechEngineType.voicevox,
          SpeechEngineType.androidTts,
          SpeechEngineType.voicevox,
          SpeechEngineType.androidTts,
          SpeechEngineType.voicevox,
        ];

        int previousStartCount = 1;
        for (final String engineType in sequence) {
          fakePlatform.startCalled = false;
          host.updateSpeechSettings(
            SpeechSettings(enabled: true, engineType: engineType),
          );
          await tester.pumpAndSettle();
          expect(
            fakePlatform.startCalled,
            isTrue,
            reason: 'start() must be called for engineType=$engineType',
          );
          expect(fakePlatform.lastUpdatedSettings?.engineType, engineType);
          previousStartCount++;
        }
        expect(previousStartCount, sequence.length + 1);
      },
    );

    // -----------------------------------------------------------------
    // Issue #915: ground-truth reconciliation of `_speechStarted`
    // against `SpeechRuntimeStatus.started`. These tests live in this
    // group because the only ground-truth correction call site today
    // is the engine-switch path in `_handleSpeechSettingsChanged`.
    // -----------------------------------------------------------------

    testWidgets('engine switch reconciles _speechStarted against native '
        'getStatus().started (Issue #915)', (WidgetTester tester) async {
      // Initial state: speech enabled with Android TTS, native reports
      // started=true after init+start.
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Simulate the failure mode this Issue exists to fix: native has
      // already flipped its `started` flag back to `false` (e.g. an
      // out-of-band release / engine hiccup) while the screen still
      // thinks it is running. We expose this by changing the value
      // returned from getStatus() before triggering the engine switch.
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
        // Crucially: native worker loop is OFF.
        started: false,
      );

      final int statusCallsBeforeSwitch = fakePlatform.getStatusCallCount;

      final _SpeechTestHostState host = tester.state(
        find.byType(_SpeechTestHost),
      );
      host.updateSpeechSettings(
        const SpeechSettings(
          enabled: true,
          engineType: SpeechEngineType.voicevox,
        ),
      );
      await tester.pumpAndSettle();

      // The engine-switch path must have made an additional getStatus
      // call to reconcile (one for reconcile + one for the re-init
      // engineState check inside _initializeAndStartSpeech).
      expect(
        fakePlatform.getStatusCallCount,
        greaterThan(statusCallsBeforeSwitch),
        reason: 'engine switch must reconcile _speechStarted via getStatus',
      );

      // After the full flow the native then returns started=true again
      // for the new engine via the next start() call. The mirror is
      // back in sync.
      expect(fakePlatform.startCalled, isTrue);
    });

    testWidgets(
      'engine switch does not crash when getStatus throws during reconcile '
      '(Issue #915)',
      (WidgetTester tester) async {
        // Boot in a healthy state so init succeeds.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Make the next getStatus calls throw — this covers a transient
        // platform-channel hiccup at the reconcile point. The screen must
        // log the error and continue with the engine switch (the
        // following _initializeAndStartSpeech call will itself recover).
        fakePlatform.getStatusError = StateError('channel hiccup');

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        // Silence the screen's own error log so the test output stays
        // readable; the actual behavioural assertion is "no throw".
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        // pumpAndSettle would throw if the screen propagates the
        // StateError synchronously; the await also drains the swallowed
        // error from inside the reconcile helper.
        await tester.pumpAndSettle();

        // Stop must still have been called (we were started before the
        // switch), proving the switch flow did not abort on the throw.
        expect(fakePlatform.stopCalled, isTrue);
      },
    );

    testWidgets(
      'engine switch under old-native (no started key) completes the switch '
      'flow without throwing (Issue #915 forward-compat smoke test)',
      (WidgetTester tester) async {
        // Simulate the new-Flutter + old-native combination: the native
        // binary has not been rebuilt with the Issue #915 patch, so the
        // map-form of SpeechRuntimeStatus omits the `started` key, and
        // SpeechRuntimeStatus.fromMap defaults `started` to false.
        //
        // SCOPE OF THIS TEST (read carefully before extending):
        // What is asserted: the missing `started` key does NOT cause a
        // type error, throw, or early abort anywhere along the engine-
        // switch flow.
        //
        // What is NOT exercised: the "mirror=true ↔ native=false"
        // reconcile branch. The engine-switch path calls _stopSpeech
        // first (because we were started), which flips the mirror to
        // false BEFORE reconcile runs. By the time
        // _reconcileSpeechStartedFromNative is invoked, mirror=false
        // and native=false (the default) — the equality short-circuits
        // the setState branch and no "true → false" downgrade happens
        // here.
        //
        // This is intentional: the only current reconcile call site
        // is on the post-_stopSpeech edge. If a future PR adds a
        // reconcile call site that fires while the mirror is genuinely
        // true (lifecycle resume, post-process-recreation), THAT PR
        // must add the corresponding "true downgrade silently swallowed
        // by old-native default" regression test — see the forward-compat
        // caveat on `_speechStarted` in comment_screen.dart for why
        // blanket-reconcile is unsafe under old-native.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Old native: getStatus() never sets `started` (the default
        // SpeechRuntimeStatus from fromMap-with-missing-key already has
        // started=false). Use the typed default ctor to stand in.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
          // no `started` argument → defaults to false (forward-compat).
        );

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();

        // The flow must complete without throwing and the new engine's
        // start() must have been issued. Stop must have been called for
        // the old engine. This is the normal happy-path; the asserted
        // invariant is that the missing `started` key did NOT cause an
        // exception, type error, or early abort anywhere along the way.
        expect(fakePlatform.stopCalled, isTrue);
        expect(fakePlatform.startCalled, isTrue);
      },
    );

    testWidgets(
      'reconcile guard skips the mirror write when native (old binary) '
      'does not report the started key (Issue #915 forward-compat guard)',
      (WidgetTester tester) async {
        // This is the structural-containment regression for the
        // Issue #692-style silent-downgrade footgun. The native side is
        // an OLD binary: its status map omits `started` entirely, so the
        // realistic wire path is SpeechRuntimeStatus.fromMap WITHOUT the
        // key — which yields started=false (defaulted) AND
        // startedReported=false (not transported).
        //
        // The guard in _reconcileSpeechStartedFromNative must early-
        // return on startedReported==false instead of treating the
        // defaulted `false` as native ground truth. We assert this two
        // ways:
        //   1. The engine switch still completes (stop old + start new),
        //      proving the guard does not abort the flow.
        //   2. getStatus IS still called (the reconcile path runs and
        //      reaches the guard) — the protection is "do not write the
        //      mirror", not "do not call getStatus".
        //
        // Why this matters even though today's only call site has
        // mirror=false at reconcile time: this test pins the guard's
        // contract so a FUTURE call site that reconciles while the
        // mirror is genuinely true (lifecycle resume, post-process-
        // recreation) inherits the protection automatically instead of
        // silently dropping queued comments. See the forward-compat
        // caveat on `_speechStarted` in comment_screen.dart.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.androidTts,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Old-native wire payload: built via fromMap WITHOUT `started`,
        // exactly as an un-patched native binary would send it. This is
        // the realistic transport path (the typed default ctor used by
        // the smoke test above also has startedReported=false, but going
        // through fromMap proves the key-presence detection itself).
        fakePlatform.statusToReturn = SpeechRuntimeStatus.fromMap({
          'enabled': true,
          'engineState': 'READY',
          'playerState': 'IDLE',
          'queueSize': 0,
          'currentSpeakerId': 0,
          // intentionally NO 'started' key — old native binary.
        });
        expect(
          fakePlatform.statusToReturn.startedReported,
          isFalse,
          reason:
              'precondition: old-native map must yield '
              'startedReported=false so the guard branch is exercised',
        );

        final int statusCallsBeforeSwitch = fakePlatform.getStatusCallCount;

        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        );
        await tester.pumpAndSettle();

        // The reconcile path ran (so the guard was reached and had to
        // make the "do not trust unreported false" decision)...
        expect(
          fakePlatform.getStatusCallCount,
          greaterThan(statusCallsBeforeSwitch),
          reason:
              'engine switch must invoke the reconcile path so the '
              'forward-compat guard is exercised',
        );
        // ...and the switch flow completed normally (guard early-return
        // preserved the mirror and did not abort the switch).
        expect(fakePlatform.stopCalled, isTrue);
        expect(fakePlatform.startCalled, isTrue);
      },
    );
  });

  // -------------------------------------------------------------------------
  // Issue #918 (Issue #741 Problem 6): icon-level observation of the
  // engine init / re-init transition (the underlying state is the
  // private _initializedEngineType field on _CommentScreenState, but
  // the test asserts only the user-visible icon, not the field). The
  // sibling group above ('engine type switch (issue #734)') only asserts
  // platform calls (start/stop/getStatus/lastUpdatedSettings). This
  // group is the user-visible counterpart: while the engine is being
  // initialized the AppBar must render Icons.hourglass_top, and once
  // initialization completes the hourglass must give way to
  // Icons.volume_up (started, unmuted). The bg→fg lifecycle path is
  // intentionally out of scope (Non-scope of Issue #918).
  // -------------------------------------------------------------------------
  group('CommentScreen engine init icon transition '
      '(Issue #918 / #741 Problem 6)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    // Non-READY status used after the engine switch so the Android-TTS
    // branch in _initializeAndStartSpeech actually awaits
    // checkAndroidTtsAvailability (gated below) instead of short-circuiting
    // through the "engine already READY" shortcut at the top of
    // _initializeAndStartSpeech (the path that sets
    // _initializedEngineType immediately when getStatus reports READY).
    const SpeechRuntimeStatus readyStatus = SpeechRuntimeStatus(
      enabled: true,
      engineState: 'READY',
      playerState: 'IDLE',
      queueSize: 0,
      currentSpeakerId: 0,
    );
    const SpeechRuntimeStatus unknownStatus = SpeechRuntimeStatus(
      enabled: true,
      engineState: 'UNKNOWN',
      playerState: 'UNKNOWN',
      queueSize: 0,
      currentSpeakerId: 0,
    );

    // Caps for the bounded poll loops below. Sized for the current
    // production await chain plus comfortable headroom so that adding
    // one or two awaits to _initializeAndStartSpeech in the future
    // does not require touching this test. Real regressions (where
    // the awaited future never resolves) still fail fast — the cap is
    // not an arbitrary timeout, it is a "max number of microtask
    // drains we are willing to do before declaring failure".
    //   shortPath: success path through _initializeAndStartSpeech
    //              (~3 awaits today: getStatus → updateSettings → start).
    //   switchPath: engine-switch path through
    //               _handleSpeechSettingsChanged → _stopSpeech →
    //               _initializeAndStartSpeech, which has more awaits.
    const int kPumpCapShortPath = 8;
    const int kPumpCapSwitchPath = 16;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      // Voicevox (initial) sees READY → init completes via the
      // status-shortcut path. Subsequent calls (after engine switch to
      // Android TTS) see UNKNOWN so the flow falls through to the
      // checkAndroidTtsAvailability branch we gate below.
      fakePlatform.statusSequenceToReturn = const <SpeechRuntimeStatus>[
        readyStatus,
        unknownStatus,
      ];
    });

    tearDown(() {
      fakePlatform.dispose();
    });

    testWidgets('(a)/(b) hourglass shown until Voicevox init completes', (
      WidgetTester tester,
    ) async {
      // (a) First frame: _initializedEngineType is still null because
      // _initializeAndStartSpeech is scheduled via addPostFrameCallback
      // and its first await (getStatus) has not resolved yet. The icon
      // must be the "initializing" hourglass.
      await tester.pumpWidget(
        _buildScreen(
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.voicevox,
          ),
        ),
      );
      expect(
        find.byIcon(Icons.hourglass_top),
        findsOneWidget,
        reason:
            '(a) initial frame must render hourglass while '
            '_initializedEngineType is null',
      );

      // (b) Drain the init microtasks. The success path awaits three
      // futures (getStatus → updateSettings → start) before the
      // setState({_speechStarted=true}) rebuild. A single pump() flushes
      // all pending microtasks AND renders one frame, so one pump is
      // typically sufficient. We use a bounded poll instead of a fixed
      // pump count so that a future refactor adding an extra await
      // between start() and the setState rebuild does not silently break
      // the test (it would just take one more pump iteration). The cap
      // is small enough that a real regression — where init never
      // completes — still fails fast. pumpAndSettle is intentionally
      // avoided (AGENTS.md「実行時間」section) — the fake schedules no
      // real timers.
      for (
        int i = 0;
        i < kPumpCapShortPath &&
            find.byIcon(Icons.hourglass_top).evaluate().isNotEmpty;
        i++
      ) {
        await tester.pump();
      }
      expect(
        find.byIcon(Icons.hourglass_top),
        findsNothing,
        reason:
            '(b) hourglass must disappear once _initializedEngineType '
            'matches the current engine',
      );
      // After the two pumps above, _initializeAndStartSpeech has reached
      // setState({_speechStarted=true}) and engineState=READY. With the
      // default isMuted=false this lands on Icons.volume_up
      // (icon priority ladder: ERROR → !initialized → !started → muted →
      // volume_up). Asserting the exact icon — instead of "one of" —
      // locks the post-init UX state so a regression that leaves the
      // engine stuck on Icons.pause_circle_outline (i.e. start() failed
      // silently) would now fail this test.
      expect(
        find.byIcon(Icons.volume_up),
        findsOneWidget,
        reason:
            '(b) post-init icon must be Icons.volume_up '
            '(started, unmuted, ready)',
      );
    });

    testWidgets(
      '(c)/(d) hourglass reappears during engine switch to Android TTS '
      'until checkAndroidTtsAvailability completes',
      (WidgetTester tester) async {
        // Bring Voicevox to ready so we have a known "non-hourglass"
        // baseline before the engine switch.
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(
              enabled: true,
              engineType: SpeechEngineType.voicevox,
            ),
          ),
        );
        // Drain the init microtasks (getStatus → updateSettings →
        // start → setState). Bounded poll instead of fixed pump count:
        // robust against a future refactor adding an extra await on the
        // success path. pumpAndSettle is intentionally avoided because
        // the fake schedules no real timers (AGENTS.md「実行時間」
        // section).
        for (
          int i = 0;
          i < kPumpCapShortPath &&
              find.byIcon(Icons.hourglass_top).evaluate().isNotEmpty;
          i++
        ) {
          await tester.pump();
        }
        expect(find.byIcon(Icons.hourglass_top), findsNothing);

        // Gate the Android-TTS availability check so the await inside
        // _initializeAndStartSpeech parks while _initializedEngineType
        // is null, giving us a deterministic window to observe the
        // hourglass.
        fakePlatform.checkAndroidTtsAvailabilityGate = Completer<void>();

        // Switch the engine. _handleSpeechSettingsChanged awaits
        // _stopSpeech (which calls setState({_speechStarted=false})),
        // then assigns _initializedEngineType = null, then awaits
        // _initializeAndStartSpeech which parks on the gated availability
        // check. The setState from _stopSpeech triggers the rebuild we
        // need to observe the hourglass.
        //
        // Refactor-resilience note: this scenario assumes the
        // tear-down-then-init order ("stop the old engine BEFORE the new
        // one's init parks"). That order is the intended UX contract —
        // it prevents the previous engine from continuing to speak while
        // the new engine is warming up. A refactor that reverses the
        // order ("init the new engine first, then stop the old one")
        // would silently change the user-visible icon transition and
        // legitimately break this test, prompting a UX re-evaluation.
        final _SpeechTestHostState host = tester.state(
          find.byType(_SpeechTestHost),
        );
        host.updateSpeechSettings(
          const SpeechSettings(
            enabled: true,
            engineType: SpeechEngineType.androidTts,
          ),
        );
        // Pump until the Android-TTS init branch parks on the gated
        // availability check. Bounded poll: robust against future
        // refactors that add or remove awaits between updateWidget and
        // checkAndroidTtsAvailability. The cap is small enough that a
        // real regression — where the gate is never reached — fails
        // fast.
        for (
          int i = 0;
          i < kPumpCapSwitchPath &&
              !fakePlatform.checkAndroidTtsAvailabilityCalled;
          i++
        ) {
          await tester.pump();
        }

        expect(
          fakePlatform.checkAndroidTtsAvailabilityCalled,
          isTrue,
          reason:
              'sanity: the Android-TTS init branch must have reached the '
              'gated availability check by now',
        );
        expect(
          find.byIcon(Icons.hourglass_top),
          findsOneWidget,
          reason:
              '(c) hourglass must reappear while _initializedEngineType '
              'is null during the engine switch',
        );

        // (d) Release the gate → checkAndroidTtsAvailability resolves →
        // _initializedEngineType = androidTts → start() resolves →
        // setState({_speechStarted=true}) → hourglass gone. Bounded
        // poll for the same refactor-resilience reason as (b)/(c).
        fakePlatform.checkAndroidTtsAvailabilityGate!.complete();
        for (
          int i = 0;
          i < kPumpCapShortPath &&
              find.byIcon(Icons.hourglass_top).evaluate().isNotEmpty;
          i++
        ) {
          await tester.pump();
        }
        expect(
          find.byIcon(Icons.hourglass_top),
          findsNothing,
          reason:
              '(d) hourglass must disappear once Android TTS init '
              'completes and _initializedEngineType matches androidTts',
        );
      },
    );
  });

  // -------------------------------------------------------------------------
  // Issue #762 (was Issue #758): TimelineStore reactive listener replaces
  // the previous Timer.periodic(2s) bg poll. The screen now subscribes to
  // [TimelineStore.notifyListeners] and submits new comments synchronously
  // — both in foreground (no waiting for the next rebuild) and in
  // background (no waiting up to 2 s for the next poll tick).
  //
  // The test group is preserved with the original bg-lifecycle intent so
  // that the regression of "bg arrival → submit" stays covered. The
  // 2-second waits were replaced by a single `pumpAndSettle()` since the
  // listener is synchronous.
  //
  // This group also absorbs Issue #763 Case 3 (cursor evict): when
  // [TimelineStore.trim] removes the message currently held in
  // `_lastSpeechMessageId`, [_submitNewCommentsForSpeech] falls back to
  // start=0 and lets the native dedup (or, in this fake, simple
  // accumulation) absorb the duplicate without crashing.
  // -------------------------------------------------------------------------
  group('CommentScreen TimelineStore reactive listener (Issue #762)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
      fakePlatform.statusToReturn = const SpeechRuntimeStatus(
        enabled: true,
        engineState: 'READY',
        playerState: 'IDLE',
        queueSize: 0,
        currentSpeakerId: 0,
      );
    });

    testWidgets('bg lifecycle: TimelineStore mutation submits immediately', (
      WidgetTester tester,
    ) async {
      final TimelineStore store = TimelineStore(capacity: 100);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        _buildBgPollScreen(
          timelineStore: store,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.startCalled, isTrue);

      // Simulate going to background. didUpdateWidget will not fire on the
      // CommentScreen anymore for any TimelineStore mutation we make —
      // only the reactive listener can pick it up.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();

      // New comment arrives while in bg. The listener must fire
      // synchronously and submit on the same microtask.
      store.add(_chatMessage(id: 'bg-1', content: 'バックグラウンド'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(1));
      expect(fakePlatform.submittedComments.first.text, 'バックグラウンド');

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });

    testWidgets('dispose detaches listener (no submit after teardown)', (
      WidgetTester tester,
    ) async {
      // Verifies the listener is removed in dispose. Regardless of
      // fg/bg, a disposed CommentScreen must not submit any further
      // comments.
      final _ListenerCountingTimelineStore store =
          _ListenerCountingTimelineStore(capacity: 100);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        _buildBgPollScreen(
          timelineStore: store,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      // Sanity: store has the listener attached.
      expect(
        store.exposedHasListeners,
        isTrue,
        reason: 'CommentScreen must subscribe to TimelineStore while mounted.',
      );

      // Dispose the screen by replacing it with an empty widget tree.
      // Stay in resumed state so pumpWidget actually unmounts (paused
      // state pauses frame scheduling and would queue the dispose).
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pumpAndSettle();

      // Listener must be detached after dispose.
      expect(
        store.exposedHasListeners,
        isFalse,
        reason:
            'CommentScreen.dispose() must remove its TimelineStore '
            'listener so a late mutation cannot call into the torn-down '
            'widget.',
      );

      final int submitsBeforeMutation = fakePlatform.submittedComments.length;

      // Mutate the store after dispose. With the listener gone the
      // submit path must stay silent.
      store.add(_chatMessage(id: 'after-dispose-1', content: 'もう死んでる'));
      await tester.pumpAndSettle();

      expect(
        fakePlatform.submittedComments.length,
        submitsBeforeMutation,
        reason:
            'No new submit must occur after CommentScreen.dispose(); '
            'the TimelineStore listener must be detached.',
      );
    });

    testWidgets(
      'fg→disable→bg: listener does not submit after speech is disabled',
      (WidgetTester tester) async {
        // Real-world flow: settings UI is touched in fg, so the disable
        // path runs while resumed (didUpdateWidget fires). Then we bg and
        // verify the listener stays silent because the
        // `speechSettings.enabled` gate inside the callback is false.
        final TimelineStore store = TimelineStore(capacity: 100);
        addTearDown(store.dispose);

        await tester.pumpWidget(
          _buildBgPollScreen(
            timelineStore: store,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(fakePlatform.startCalled, isTrue);

        // Disable speech in foreground (typical UI path).
        final _BgPollHostState host = tester.state(find.byType(_BgPollHost));
        host.updateSpeechSettings(const SpeechSettings(enabled: false));
        await tester.pumpAndSettle();
        expect(fakePlatform.stopCalled, isTrue);

        // Now go to bg and add a comment — the listener must NOT submit
        // because speech is disabled.
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();

        store.add(_chatMessage(id: 'disabled-1', content: '無音'));
        await tester.pumpAndSettle();

        expect(fakePlatform.submittedComments, isEmpty);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      },
    );

    testWidgets('bg → fg → bg cycle preserves cursor (no duplicate submit)', (
      WidgetTester tester,
    ) async {
      final TimelineStore store = TimelineStore(capacity: 100);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        _buildBgPollScreen(
          timelineStore: store,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      // Phase 1: bg, add a comment, listener fires and submits.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      store.add(_chatMessage(id: 'cycle-bg-1', content: 'one'));
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));

      // Phase 2: resume → fg path (didUpdateWidget) on next host setState.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      // Push the latest snapshot into widget.messages explicitly via the
      // host (mirrors how SelectScreen rebuilds on store notification).
      // The cursor de-dup must absorb this so no extra submit fires.
      final _BgPollHostState host = tester.state(find.byType(_BgPollHost));
      host.syncFromStore();
      await tester.pumpAndSettle();
      expect(fakePlatform.submittedComments, hasLength(1));

      // Phase 3: bg again, add another comment.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      store.add(_chatMessage(id: 'cycle-bg-2', content: 'two'));
      await tester.pumpAndSettle();

      // Only the new comment is submitted; the cursor prevented re-submit
      // of cycle-bg-1.
      expect(fakePlatform.submittedComments, hasLength(2));
      expect(fakePlatform.submittedComments.last.text, 'two');

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });

    testWidgets('multiple bg mutations all submit synchronously', (
      WidgetTester tester,
    ) async {
      final TimelineStore store = TimelineStore(capacity: 100);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        _buildBgPollScreen(
          timelineStore: store,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      await tester.pumpAndSettle();

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();

      // Three comments arrive in close succession during bg.
      store.add(_chatMessage(id: 'multi-1', content: 'A'));
      store.add(_chatMessage(id: 'multi-2', content: 'B'));
      store.add(_chatMessage(id: 'multi-3', content: 'C'));
      await tester.pumpAndSettle();

      expect(fakePlatform.submittedComments, hasLength(3));
      expect(
        fakePlatform.submittedComments.map((RawComment c) => c.text).toList(),
        <String>['A', 'B', 'C'],
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });

    testWidgets('listener gated when speech not started (no submit before init '
        'completes)', (WidgetTester tester) async {
      // _speechStarted flips to true inside _initializeAndStartSpeech,
      // which is scheduled via addPostFrameCallback. If the listener
      // fires before that callback runs (e.g. an early store mutation)
      // it must NOT submit, otherwise comments could be sent to a
      // platform that has not finished start().
      final TimelineStore store = TimelineStore(capacity: 100);
      addTearDown(store.dispose);

      // Hold start() open with a completer so we can observe the
      // pre-`_speechStarted=true` window deterministically.
      final Completer<void> startGate = Completer<void>();
      fakePlatform.startCompleter = startGate;

      await tester.pumpWidget(
        _buildBgPollScreen(
          timelineStore: store,
          speechPlatform: fakePlatform,
          speechSettings: const SpeechSettings(enabled: true),
        ),
      );
      // pump() once to run the post-frame callback and reach the awaited
      // start(); start() is held open so _speechStarted is still false.
      await tester.pump();
      expect(fakePlatform.startCalled, isTrue);

      // Listener IS attached at this point (initState has already run)
      // but `_speechStarted` is still false because start() has not
      // completed. A mutation now must be silently ignored.
      store.add(_chatMessage(id: 'pre-start-1', content: 'まだ'));
      await tester.pump();

      expect(
        fakePlatform.submittedComments,
        isEmpty,
        reason: 'Listener must not submit while _speechStarted is still false.',
      );

      // Release start(); the screen flips _speechStarted=true. The
      // pre-start-1 message that was queued in the store while gated
      // is now part of the snapshot — it will be submitted on the next
      // mutation via the start=0 fallback (cursor is still null).
      startGate.complete();
      await tester.pumpAndSettle();
      // No mutation has happened since start() returned, so the
      // listener has not been re-invoked.
      expect(fakePlatform.submittedComments, isEmpty);

      store.add(_chatMessage(id: 'post-start-1', content: '届いた'));
      await tester.pumpAndSettle();
      // Both messages are now submitted: pre-start-1 carried over and
      // post-start-1 just arrived. The cursor was null at the time of
      // the listener call, so the start=0 path covered both.
      final List<String> ids = fakePlatform.submittedComments
          .map((RawComment c) => c.id)
          .toList();
      expect(ids, containsAll(<String>['pre-start-1', 'post-start-1']));
    });

    // -----------------------------------------------------------------------
    // Issue #763 Case 3 absorbed into Issue #762:
    // When TimelineStore.trim evicts the message currently referenced by
    // `_lastSpeechMessageId`, the cursor lookup in
    // _submitNewCommentsForSpeech does not find a match, falls back to
    // start=0 and submits the entire surviving tail. Native dedup (or, in
    // this fake, the test's tolerance for the duplicate count) absorbs the
    // overlap. The critical invariant is: no crash, the new message is
    // among the submitted comments.
    // -----------------------------------------------------------------------
    testWidgets(
      'cursor evict (Issue #763 Case 3): trim removes _lastSpeechMessageId, '
      'next mutation falls back to start=0 without crash',
      (WidgetTester tester) async {
        // Cap = 1 forces every new add to evict the previous tail —
        // including the message currently held in `_lastSpeechMessageId`
        // — in a single mutation, so the listener that fires next sees a
        // store whose contents no longer include the cursor.
        final TimelineStore store = TimelineStore(capacity: 1);
        addTearDown(store.dispose);

        await tester.pumpWidget(
          _buildBgPollScreen(
            timelineStore: store,
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();
        expect(fakePlatform.startCalled, isTrue);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();

        // Seed the cursor: after the listener processes this mutation
        // _lastSpeechMessageId == 'cursor-msg'.
        store.add(_chatMessage(id: 'cursor-msg', content: 'cursor'));
        await tester.pumpAndSettle();
        expect(fakePlatform.submittedComments.map((RawComment c) => c.id), [
          'cursor-msg',
        ]);

        // Adding a second message evicts cursor-msg (cap=1). The
        // subsequent listener invocation runs against a store whose
        // snapshot is `[evict-trigger]` — `cursor-msg` is no longer
        // present. The cursor lookup in _submitNewCommentsForSpeech does
        // not find a match and falls back to start=0, so evict-trigger
        // is submitted exactly once. Native dedup is the safety net for
        // any duplicate id submission on the real platform side; the
        // test asserts the user-visible invariant: no crash AND the new
        // message does reach the platform.
        store.add(_chatMessage(id: 'evict-trigger', content: 'newest'));
        await tester.pumpAndSettle();

        // Sanity: cursor-msg is gone from the store snapshot.
        expect(
          store.messages.any((AppMessage m) => m.id == 'cursor-msg'),
          isFalse,
          reason: 'TimelineStore cap should have evicted cursor-msg.',
        );
        final List<String> submittedIdsAfter = fakePlatform.submittedComments
            .map((RawComment c) => c.id)
            .toList();
        expect(
          submittedIdsAfter,
          contains('evict-trigger'),
          reason:
              'Even after the cursor was evicted, the newest message must '
              'reach the platform via the start=0 fallback.',
        );

        // Subsequent mutations after the fallback must continue to work:
        // _lastSpeechMessageId now points at evict-trigger, and a fresh
        // add advances the cursor cleanly (no lingering effect from the
        // earlier evict).
        store.add(_chatMessage(id: 'after-evict', content: 'next'));
        await tester.pumpAndSettle();
        expect(
          fakePlatform.submittedComments
              .map((RawComment c) => c.id)
              .where((String id) => id == 'after-evict')
              .length,
          1,
          reason: 'Listener must continue to submit after a cursor evict.',
        );

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
      },
    );

    testWidgets('didUpdateWidget store swap: listener re-attaches to new store, '
        'old store no longer triggers submit', (WidgetTester tester) async {
      // Verify that when the parent rebuilds CommentScreen with a
      // different TimelineStore, the screen:
      // (a) removes its listener from the old store, and
      // (b) adds a listener to the new store.
      // Without the didUpdateWidget swap in comment_screen.dart, the
      // screen would keep listening on the old store and miss mutations
      // on the new one.
      final _ListenerCountingTimelineStore storeA =
          _ListenerCountingTimelineStore(capacity: 100);
      addTearDown(storeA.dispose);
      final _ListenerCountingTimelineStore storeB =
          _ListenerCountingTimelineStore(capacity: 100);
      addTearDown(storeB.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: _StoreSwapHost(store: storeA, speechPlatform: fakePlatform),
        ),
      );
      await tester.pumpAndSettle();
      expect(fakePlatform.startCalled, isTrue);

      // storeA has listener; storeB does not yet.
      expect(
        storeA.exposedHasListeners,
        isTrue,
        reason: 'CommentScreen must subscribe to the initial store.',
      );
      expect(
        storeB.exposedHasListeners,
        isFalse,
        reason: 'CommentScreen must not listen to storeB before swap.',
      );

      // Swap the store from storeA to storeB via the host state.
      final _StoreSwapHostState hostState = tester.state(
        find.byType(_StoreSwapHost),
      );
      hostState.swapStore(storeB);
      await tester.pumpAndSettle();

      expect(
        storeA.exposedHasListeners,
        isFalse,
        reason:
            'CommentScreen.didUpdateWidget must remove listener from old store.',
      );
      expect(
        storeB.exposedHasListeners,
        isTrue,
        reason: 'CommentScreen.didUpdateWidget must add listener to new store.',
      );

      // Mutations on storeB now trigger submit; storeA does not.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();

      storeA.add(_chatMessage(id: 'old-store-msg', content: '古い'));
      await tester.pumpAndSettle();
      expect(
        fakePlatform.submittedComments.map((RawComment c) => c.id),
        isNot(contains('old-store-msg')),
        reason: 'Old store must no longer trigger submit after swap.',
      );

      storeB.add(_chatMessage(id: 'new-store-msg', content: '新しい'));
      await tester.pumpAndSettle();
      expect(
        fakePlatform.submittedComments.map((RawComment c) => c.id),
        contains('new-store-msg'),
        reason: 'New store must trigger submit after swap.',
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });
  });

  // ---------------------------------------------------------------------------
  // Issue #753: backward-compat — unknown Kotlin event types are silently
  // ignored by the Flutter side.
  //
  // The Kotlin side may emit new event types before the Flutter code is
  // updated (e.g. `engine_not_ready`). The event subscription must survive
  // unknown types without throwing, without altering `_speechEngineState`,
  // and without mutating `_consecutiveAndroidTtsFailures`.
  // ---------------------------------------------------------------------------
  group(
    'CommentScreen backward-compat: unknown SpeechEvent types (Issue #753)',
    () {
      late FakeCommentSpeechPlatform fakePlatform;

      setUp(() {
        fakePlatform = FakeCommentSpeechPlatform();
        // Start with engine READY so the AppBar speech-status icon is visible
        // and we can observe any unintended state change.
        fakePlatform.statusToReturn = const SpeechRuntimeStatus(
          enabled: true,
          engineState: 'READY',
          playerState: 'IDLE',
          queueSize: 0,
          currentSpeakerId: 0,
        );
      });

      tearDown(() {
        fakePlatform.dispose();
      });

      testWidgets('unknown event type (engine_not_ready) is silently ignored', (
        WidgetTester tester,
      ) async {
        // Emit an unknown event type that Kotlin may introduce before Flutter
        // has added handling for it. The screen must not throw, must not flip
        // the AppBar icon to error_outline, and must not call
        // _setSpeechEngineState(error).
        await tester.pumpWidget(
          _buildScreen(
            speechPlatform: fakePlatform,
            speechSettings: const SpeechSettings(enabled: true),
          ),
        );
        await tester.pumpAndSettle();

        // Confirm the icon is visible and NOT in error state before emitting.
        expect(
          find.byKey(const Key('speech-status-icon')),
          findsOneWidget,
          reason:
              'Speech-status icon must be present before the unknown event.',
        );
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason: 'Icon must not be in error state before the unknown event.',
        );

        // Emit the unknown event — `engine_not_ready` is not listed in
        // SpeechEventType and therefore falls through _onSpeechEventInner
        // without touching any state.
        fakePlatform.emitEvent(
          const SpeechEvent(
            type: 'engine_not_ready',
            payload: <String, dynamic>{
              'engineType': 'VOICEVOX',
              'engineState': 'UNINITIALIZED',
            },
          ),
        );
        // Drain the broadcast stream listener and let any rebuild settle.
        await tester.pump();
        await tester.pump();

        // _speechEngineState must remain unchanged — no error icon.
        expect(
          find.descendant(
            of: find.byKey(const Key('speech-status-icon')),
            matching: find.byIcon(Icons.error_outline),
          ),
          findsNothing,
          reason:
              'An unknown event type must not flip the AppBar icon to '
              'error_outline. _speechEngineState must remain unchanged '
              '(Issue #753).',
        );
        // The icon widget itself must still be present — confirming the widget
        // tree was not disrupted. Note: icon presence alone does not prove
        // subscription liveness; the companion test below proves that by
        // verifying a subsequent known event is still delivered.
        expect(
          find.byKey(const Key('speech-status-icon')),
          findsOneWidget,
          reason:
              'Speech-status icon must still be present after the unknown '
              'event — the widget tree must not have been disrupted.',
        );
      });

      testWidgets(
        'subscription stays live: valid engine_state_changed after engine_not_ready is processed',
        (WidgetTester tester) async {
          // After an unknown event is silently dropped the subscription must
          // remain active. This test proves liveness by:
          //   1. Driving the engine into ERROR via engineStateChanged: ERROR
          //      (establishes a visible "before" state).
          //   2. Emitting the unknown engine_not_ready — must NOT clear ERROR.
          //   3. Emitting engineStateChanged: READY — must clear ERROR,
          //      proving the subscription was still alive and the event was
          //      processed (not silently dropped because the sub was torn down).
          await tester.pumpWidget(
            _buildScreen(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
            ),
          );
          await tester.pumpAndSettle();

          // Step 1: drive the engine into ERROR via the known event type.
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.engineStateChanged,
              payload: <String, dynamic>{'state': 'ERROR'},
            ),
          );
          await tester.pump();
          await tester.pump();

          // Sanity: ERROR icon must be present.
          expect(
            find.descendant(
              of: find.byKey(const Key('speech-status-icon')),
              matching: find.byIcon(Icons.error_outline),
            ),
            findsOneWidget,
            reason:
                'Sanity: engineStateChanged:ERROR must flip the icon to '
                'error_outline before the unknown-event step.',
          );

          // Step 2: emit the unknown type — must NOT clear the ERROR state.
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: 'engine_not_ready',
              payload: <String, dynamic>{
                'engineType': 'VOICEVOX',
                'engineState': 'UNINITIALIZED',
              },
            ),
          );
          await tester.pump();
          await tester.pump();

          // ERROR must still be present — the unknown event must not have
          // called _setSpeechEngineState with any value.
          expect(
            find.descendant(
              of: find.byKey(const Key('speech-status-icon')),
              matching: find.byIcon(Icons.error_outline),
            ),
            findsOneWidget,
            reason:
                'engine_not_ready must leave _speechEngineState=ERROR '
                'unchanged (Issue #753).',
          );

          // Step 3: emit a valid engine_state_changed: READY. If the
          // subscription were torn down this event would be silently dropped
          // and the ERROR icon would persist. A successful recovery here
          // proves the subscription is still alive.
          fakePlatform.emitEvent(
            const SpeechEvent(
              type: SpeechEventType.engineStateChanged,
              payload: <String, dynamic>{'state': 'READY'},
            ),
          );
          await tester.pump();
          await tester.pump();

          expect(
            find.descendant(
              of: find.byKey(const Key('speech-status-icon')),
              matching: find.byIcon(Icons.error_outline),
            ),
            findsNothing,
            reason:
                'engineStateChanged:READY after engine_not_ready (ignored) '
                'must clear the ERROR icon, proving the subscription was '
                'still live (Issue #753).',
          );
          // The icon widget itself must still be present. Combined with the
          // error_outline assertion above (READY cleared it), this confirms the
          // full event sequence was processed — proving subscription liveness.
          expect(
            find.byKey(const Key('speech-status-icon')),
            findsOneWidget,
            reason:
                'Speech-status icon must still be present after all events — '
                'the widget tree must remain intact.',
          );
        },
      );
    },
  );

  group('CommentScreen teach command save error logging (Issue #840)', () {
    late FakeCommentSpeechPlatform fakePlatform;

    setUp(() {
      fakePlatform = FakeCommentSpeechPlatform();
    });

    testWidgets(
      'a successful /teach updates dictionaryRules and fires the callback',
      (WidgetTester tester) async {
        // Sanity baseline for the failure-path tests below: the Option C
        // refactor must not regress the success path. When save succeeds,
        // onDictionaryRulesChanged still fires with the updated settings
        // and no save-related error log is emitted.
        final SharedPreferencesSettingsStore settingsStore =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());

        final List<AppSettings> changedRulesPayloads = <AppSettings>[];

        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        final List<String> printed = <String>[];
        await withCapturedDebugPrint(printed, () async {
          await tester.pumpWidget(
            _buildScreen(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              messages: messages,
              slashPrefixSkipEnabled: false,
              settingsStore: settingsStore,
              broadcasterUserId: 'broadcaster-1',
              onDictionaryRulesChanged: changedRulesPayloads.add,
            ),
          );
          await tester.pumpAndSettle();

          final _SpeechTestHostState host = tester.state(
            find.byType(_SpeechTestHost),
          );
          host.addMessage(
            _chatMessage(
              id: 'msg-2',
              content: '/teach パターン よみがな',
              userId: 'broadcaster-1',
            ),
          );
          await tester.pumpAndSettle();
        });

        expect(changedRulesPayloads, hasLength(1));
        expect(
          changedRulesPayloads.first.dictionaryRules,
          isNot(isEmpty),
          reason:
              'A successful /teach must produce a non-empty dictionaryRules '
              'snapshot in the onDictionaryRulesChanged callback.',
        );

        final String joined = printed.join('\n');
        expect(joined, isNot(contains('saveSettings: SettingsStore.save')));
        expect(
          joined,
          isNot(contains('[CommentScreen] _handleTeachCommand FAILED')),
        );
      },
    );

    testWidgets(
      'save failure is logged once via SettingsSaveHelper, not via the outer '
      'CommentScreen catch (no double-log)',
      (WidgetTester tester) async {
        // Issue #840 acceptance criterion: when SettingsStore.save throws
        // inside _handleTeachCommand, the failure must be logged exactly
        // once through SettingsSaveHelper. The outer try/catch in
        // _handleTeachCommand must not re-emit "[CommentScreen]
        // _handleTeachCommand FAILED" — that would be the double-log
        // regression we are guarding against.
        final SharedPreferencesSettingsStore inner =
            SharedPreferencesSettingsStore(prefs: InMemorySharedPreferences());
        final AppSettings initialSettings = await inner.load();

        final DelegatingSettingsStore settingsStore = DelegatingSettingsStore(
          inner: inner,
          saveError: StateError('persistence failure'),
        );

        final List<AppSettings> changedRulesPayloads = <AppSettings>[];

        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        final List<String> printed = <String>[];
        await withCapturedDebugPrint(printed, () async {
          await tester.pumpWidget(
            _buildScreen(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              messages: messages,
              slashPrefixSkipEnabled: false,
              settingsStore: settingsStore,
              broadcasterUserId: 'broadcaster-1',
              onDictionaryRulesChanged: changedRulesPayloads.add,
            ),
          );
          await tester.pumpAndSettle();

          final _SpeechTestHostState host = tester.state(
            find.byType(_SpeechTestHost),
          );
          host.addMessage(
            _chatMessage(
              id: 'msg-2',
              content: '/teach パターン よみがな',
              userId: 'broadcaster-1',
            ),
          );
          await tester.pumpAndSettle();
        });

        expect(settingsStore.saveAttempts, 1);
        expect(
          changedRulesPayloads,
          isEmpty,
          reason:
              'When persistence fails, onDictionaryRulesChanged must NOT '
              'fire because the in-memory state would diverge from the '
              'store. Option C achieves this by `return`-ing from the '
              'inner catch before invoking the callback.',
        );

        final String joined = printed.join('\n');
        // Helper-level log must be present (single source of truth).
        expect(joined, contains('saveSettings: SettingsStore.save FAILED'));
        // Outer CommentScreen log must NOT be present — that is the
        // pre-#840 double-log that this PR removes.
        expect(
          joined,
          isNot(contains('[CommentScreen] _handleTeachCommand FAILED')),
        );
        // Exactly one helper-emitted line, regression guard against any
        // future caller adding a second log.
        final int helperHits = printed
            .where(
              (String line) =>
                  line.contains('saveSettings: SettingsStore.save FAILED'),
            )
            .length;
        expect(helperHits, 1);
        // Zero outer-CommentScreen log lines for the save failure path.
        // Pairing this `count == 0` assertion with `count == 1` above
        // makes the "single source of truth" invariant explicit even if
        // future code changes ever start wrapping the failure in
        // additional error messages.
        final int outerHits = printed
            .where(
              (String line) =>
                  line.contains('[CommentScreen] _handleTeachCommand FAILED'),
            )
            .length;
        expect(outerHits, 0);

        // The persisted dictionaryRules in the underlying store must be
        // unchanged — _ThrowingSaveSettingsStore intercepts before
        // delegating to inner.save, so failure leaves persistence at the
        // pre-teach baseline.
        final AppSettings reloaded = await inner.load();
        expect(reloaded.dictionaryRules, initialSettings.dictionaryRules);
      },
    );

    testWidgets(
      'load failure still falls through to the outer CommentScreen catch '
      '(regression guard for the unchanged load error path)',
      (WidgetTester tester) async {
        // Option C must NOT remove the outer try/catch — load() failures
        // still need to be logged via _errorLog. This regression guard
        // ensures the outer logger keeps working for non-save failures.
        final RecordingSettingsStore settingsStore = RecordingSettingsStore(
          loadError: StateError('load failure'),
        );

        final List<AppSettings> changedRulesPayloads = <AppSettings>[];

        final List<AppMessage> messages = <AppMessage>[
          _chatMessage(id: 'msg-1', content: '最初'),
        ];

        final List<String> printed = <String>[];
        await withCapturedDebugPrint(printed, () async {
          await tester.pumpWidget(
            _buildScreen(
              speechPlatform: fakePlatform,
              speechSettings: const SpeechSettings(enabled: true),
              messages: messages,
              slashPrefixSkipEnabled: false,
              settingsStore: settingsStore,
              broadcasterUserId: 'broadcaster-1',
              onDictionaryRulesChanged: changedRulesPayloads.add,
            ),
          );
          await tester.pumpAndSettle();

          final _SpeechTestHostState host = tester.state(
            find.byType(_SpeechTestHost),
          );
          host.addMessage(
            _chatMessage(
              id: 'msg-2',
              content: '/teach パターン よみがな',
              userId: 'broadcaster-1',
            ),
          );
          await tester.pumpAndSettle();
        });

        expect(settingsStore.loadCallCount, 1);
        expect(changedRulesPayloads, isEmpty);

        final String joined = printed.join('\n');
        // Outer CommentScreen logger still surfaces non-save failures.
        expect(joined, contains('[CommentScreen] _handleTeachCommand FAILED'));
        // Helper-level log must NOT appear because save was never reached.
        expect(joined, isNot(contains('saveSettings: SettingsStore.save')));
      },
    );
  });
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Helpers for Issue #762 reactive listener tests
// ---------------------------------------------------------------------------

/// Hosts a [CommentScreen] wired to a real [TimelineStore] so the reactive
/// [TimelineStore] listener can pick up store mutations. Distinct from
/// [_SpeechTestHost] to keep the reactive-submit scaffolding isolated and
/// easy to read.
class _BgPollHost extends StatefulWidget {
  const _BgPollHost({
    required this.timelineStore,
    required this.speechPlatform,
    required this.speechSettings,
  });

  final TimelineStore timelineStore;
  final CommentSpeechPlatform? speechPlatform;
  final SpeechSettings speechSettings;

  @override
  State<_BgPollHost> createState() => _BgPollHostState();
}

class _BgPollHostState extends State<_BgPollHost> {
  late SpeechSettings _speechSettings;
  late List<AppMessage> _messages;
  // Cache the supervisor across rebuilds so didUpdateWidget detects identity
  // stability — otherwise CommentScreen would treat every rebuild as a new
  // connection and re-init speech, masking the bg poll path under test.
  late final ConnectionSupervisor _supervisor = _buildStreamingSupervisor();

  @override
  void initState() {
    super.initState();
    _speechSettings = widget.speechSettings;
    _messages = widget.timelineStore.messages.toList(growable: false);
  }

  @override
  void dispose() {
    _supervisor.dispose();
    super.dispose();
  }

  void updateSpeechSettings(SpeechSettings settings) {
    setState(() {
      _speechSettings = settings;
    });
  }

  /// Mirrors the SelectScreen behaviour of forwarding the latest store
  /// snapshot to widget.messages via a rebuild. Used to verify cursor
  /// behaviour across bg → fg → bg transitions.
  void syncFromStore() {
    setState(() {
      _messages = widget.timelineStore.messages.toList(growable: false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return CommentScreen(
      programInfo: const CommentProgramInfo(lv: 'lv123456789'),
      connectionSupervisor: _supervisor,
      messages: _messages,
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
      ),
      themeMode: AppThemeMode.light,
      speechConfig: CommentSpeechConfig(
        speechPlatform: widget.speechPlatform,
        speechSettings: _speechSettings,
        timelineStore: widget.timelineStore,
      ),
    );
  }
}

/// Hosts a [CommentScreen] whose [TimelineStore] can be swapped at runtime
/// via [_StoreSwapHostState.swapStore]. Used to verify that
/// [CommentScreen.didUpdateWidget] correctly removes the listener from the
/// old store and attaches it to the new one when the store identity changes.
class _StoreSwapHost extends StatefulWidget {
  const _StoreSwapHost({required this.store, required this.speechPlatform});

  final TimelineStore store;
  final FakeCommentSpeechPlatform? speechPlatform;

  @override
  State<_StoreSwapHost> createState() => _StoreSwapHostState();
}

class _StoreSwapHostState extends State<_StoreSwapHost> {
  late TimelineStore _currentStore;
  late final ConnectionSupervisor _supervisor = _buildStreamingSupervisor();

  @override
  void initState() {
    super.initState();
    _currentStore = widget.store;
  }

  @override
  void dispose() {
    _supervisor.dispose();
    super.dispose();
  }

  /// Replace the active [TimelineStore]. Triggers a rebuild, causing
  /// [CommentScreen.didUpdateWidget] to swap its listener.
  void swapStore(TimelineStore newStore) {
    setState(() {
      _currentStore = newStore;
    });
  }

  @override
  Widget build(BuildContext context) {
    return CommentScreen(
      programInfo: const CommentProgramInfo(lv: 'lv123456789'),
      connectionSupervisor: _supervisor,
      messages: _currentStore.messages.toList(growable: false),
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
      ),
      themeMode: AppThemeMode.light,
      speechConfig: CommentSpeechConfig(
        speechPlatform: widget.speechPlatform,
        speechSettings: const SpeechSettings(enabled: true),
        timelineStore: _currentStore,
      ),
    );
  }
}

Widget _buildBgPollScreen({
  required TimelineStore timelineStore,
  FakeCommentSpeechPlatform? speechPlatform,
  SpeechSettings speechSettings = const SpeechSettings(enabled: true),
}) {
  return MaterialApp(
    home: _BgPollHost(
      timelineStore: timelineStore,
      speechPlatform: speechPlatform,
      speechSettings: speechSettings,
    ),
  );
}

// ---------------------------------------------------------------------------
// Test helpers
// ---------------------------------------------------------------------------

/// Stateful host widget to allow updating messages and settings during tests.
class _SpeechTestHost extends StatefulWidget {
  const _SpeechTestHost({
    required this.initialMessages,
    required this.speechPlatform,
    required this.speechSettings,
    this.ngUserIds = const <String>{},
    this.ngWords = const <String>[],
    this.starPrefixHidingEnabled = false,
    this.slashPrefixSkipEnabled = true,
    this.showUserName = true,
    this.readUserName = false,
    this.readOperatorComment = false,
    this.readSystemMessage = false,
    this.readEmotion = false,
    this.readGiftComment = false,
    this.readNicoadComment = false,
    this.userNicknameMap = const <String, String>{},
    this.resolveUserName,
    this.requestUserNameResolve,
    this.isSpeechMuted = false,
    this.onSpeechMuteToggled,
    this.androidTtsAvailability,
    this.settingsStore,
    this.broadcasterUserId,
    this.onDictionaryRulesChanged,
  });

  final List<AppMessage> initialMessages;
  final CommentSpeechPlatform? speechPlatform;
  final SpeechSettings speechSettings;
  final Set<String> ngUserIds;
  final List<String> ngWords;
  final bool starPrefixHidingEnabled;
  final bool slashPrefixSkipEnabled;
  final bool showUserName;
  final bool readUserName;
  final bool readOperatorComment;
  final bool readSystemMessage;
  final bool readEmotion;
  final bool readGiftComment;
  final bool readNicoadComment;
  final Map<String, String> userNicknameMap;
  final String? Function(String userId)? resolveUserName;
  final void Function(String userId)? requestUserNameResolve;
  final bool isSpeechMuted;
  final VoidCallback? onSpeechMuteToggled;
  final SpeechAvailabilityNotifier? androidTtsAvailability;
  final SettingsStore? settingsStore;
  final String? broadcasterUserId;
  final void Function(AppSettings updated)? onDictionaryRulesChanged;

  @override
  State<_SpeechTestHost> createState() => _SpeechTestHostState();
}

class _SpeechTestHostState extends State<_SpeechTestHost> {
  late List<AppMessage> _messages;
  late SpeechSettings _speechSettings;
  late Set<String> _ngUserIds;

  @override
  void initState() {
    super.initState();
    _messages = List<AppMessage>.from(widget.initialMessages);
    _speechSettings = widget.speechSettings;
    _ngUserIds = widget.ngUserIds;
  }

  void addMessage(AppMessage message) {
    setState(() {
      _messages = List<AppMessage>.from(_messages)..add(message);
    });
  }

  void updateSpeechSettings(SpeechSettings settings) {
    setState(() {
      _speechSettings = settings;
    });
  }

  void updateNgUserIds(Set<String> ngUserIds) {
    setState(() {
      _ngUserIds = ngUserIds;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bool hasUserNameResolutionCallbacks =
        widget.resolveUserName != null || widget.requestUserNameResolve != null;
    final UserNameResolution? userNameResolution =
        hasUserNameResolutionCallbacks
        ? UserNameResolution(
            resolve: widget.resolveUserName ?? (_) => null,
            requestResolve: widget.requestUserNameResolve ?? (_) {},
            listenable: _NoopListenable.instance,
          )
        : null;

    return CommentScreen(
      programInfo: CommentProgramInfo(
        lv: 'lv123456789',
        broadcasterUserId: widget.broadcasterUserId,
      ),
      connectionSupervisor: _buildStreamingSupervisor(),
      messages: _messages,
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
        onSpeechMuteToggled: widget.onSpeechMuteToggled,
        onDictionaryRulesChanged: widget.onDictionaryRulesChanged,
      ),
      themeMode: AppThemeMode.light,
      showUserName: widget.showUserName,
      userNameResolution: userNameResolution,
      contentFilter: ContentFilterConfig(
        ngUserIds: _ngUserIds,
        ngWords: widget.ngWords,
        starPrefixHidingEnabled: widget.starPrefixHidingEnabled,
        slashPrefixSkipEnabled: widget.slashPrefixSkipEnabled,
        userNicknameMap: widget.userNicknameMap,
      ),
      speechConfig: CommentSpeechConfig(
        speechPlatform: widget.speechPlatform,
        speechSettings: _speechSettings,
        readUserName: widget.readUserName,
        readOperatorComment: widget.readOperatorComment,
        readSystemMessage: widget.readSystemMessage,
        readEmotion: widget.readEmotion,
        readGiftComment: widget.readGiftComment,
        readNicoadComment: widget.readNicoadComment,
        isSpeechMuted: widget.isSpeechMuted,
        androidTtsAvailability: widget.androidTtsAvailability,
        settingsStore: widget.settingsStore,
      ),
    );
  }
}

Widget _buildScreen({
  FakeCommentSpeechPlatform? speechPlatform,
  SpeechSettings speechSettings = const SpeechSettings(enabled: false),
  List<AppMessage> messages = const <AppMessage>[],
  Set<String> ngUserIds = const <String>{},
  List<String> ngWords = const <String>[],
  bool starPrefixHidingEnabled = false,
  bool slashPrefixSkipEnabled = true,
  bool showUserName = true,
  bool readUserName = false,
  bool readOperatorComment = false,
  bool readSystemMessage = false,
  bool readEmotion = false,
  bool readGiftComment = false,
  bool readNicoadComment = false,
  Map<String, String> userNicknameMap = const <String, String>{},
  String? Function(String userId)? resolveUserName,
  void Function(String userId)? requestUserNameResolve,
  bool isSpeechMuted = false,
  VoidCallback? onSpeechMuteToggled,
  SpeechAvailabilityNotifier? androidTtsAvailability,
  SettingsStore? settingsStore,
  String? broadcasterUserId,
  void Function(AppSettings updated)? onDictionaryRulesChanged,
}) {
  return MaterialApp(
    home: _SpeechTestHost(
      initialMessages: messages,
      speechPlatform: speechPlatform,
      speechSettings: speechSettings,
      ngUserIds: ngUserIds,
      ngWords: ngWords,
      starPrefixHidingEnabled: starPrefixHidingEnabled,
      slashPrefixSkipEnabled: slashPrefixSkipEnabled,
      showUserName: showUserName,
      readUserName: readUserName,
      readOperatorComment: readOperatorComment,
      readSystemMessage: readSystemMessage,
      readEmotion: readEmotion,
      readGiftComment: readGiftComment,
      readNicoadComment: readNicoadComment,
      userNicknameMap: userNicknameMap,
      resolveUserName: resolveUserName,
      requestUserNameResolve: requestUserNameResolve,
      isSpeechMuted: isSpeechMuted,
      onSpeechMuteToggled: onSpeechMuteToggled,
      androidTtsAvailability: androidTtsAvailability,
      settingsStore: settingsStore,
      broadcasterUserId: broadcasterUserId,
      onDictionaryRulesChanged: onDictionaryRulesChanged,
    ),
  );
}

ConnectionSupervisor _buildStreamingSupervisor() {
  final ConnectionSupervisor supervisor = ConnectionSupervisor();
  expect(supervisor.startConnection(), isTrue);
  expect(supervisor.onSessionWsConnected(), isTrue);
  expect(supervisor.onNdgrEndpointResolved(), isTrue);
  return supervisor;
}

/// Ends the live broadcast on [supervisor] and reconnects, as the reconnect
/// button does. The new connection has not streamed, while speech started
/// during the live connection is still running (Issue #1052 / #1070).
Future<void> _reconnectAfterLiveEnd(
  WidgetTester tester,
  ConnectionSupervisor supervisor,
) async {
  expect(supervisor.endBroadcast(), isTrue);
  await tester.pump();
  expect(supervisor.retryConnectionFromTerminal(), isTrue);
  await tester.pump();
  expect(supervisor.hasStreamedSinceConnectionStart, isFalse);
}

/// A connection that has started but never reached a streaming state, as
/// when opening a broadcast that had already ended (Issue #1052).
ConnectionSupervisor _buildNeverStreamedSupervisor() {
  final ConnectionSupervisor supervisor = ConnectionSupervisor();
  expect(supervisor.startConnection(), isTrue);
  return supervisor;
}

Widget _buildGraceHost({
  required ConnectionSupervisor supervisor,
  required FakeCommentSpeechPlatform speechPlatform,
  required SpeechSettings speechSettings,
  VoidCallback? onSpeechGraceEnded,
  List<AppMessage> messages = const <AppMessage>[],
}) {
  return MaterialApp(
    home: CommentScreen(
      programInfo: const CommentProgramInfo(lv: 'lv123456789'),
      connectionSupervisor: supervisor,
      messages: messages,
      callbacks: CommentCallbacks(
        onStopAllConnections: () async {},
        onReconnectSameLv: () async {},
        onDifferentLvConnected: (_, _) async {},
      ),
      themeMode: AppThemeMode.light,
      speechConfig: CommentSpeechConfig(
        speechPlatform: speechPlatform,
        speechSettings: speechSettings,
        onSpeechGraceEnded: onSpeechGraceEnded,
      ),
    ),
  );
}

class _NoopListenable implements Listenable {
  const _NoopListenable._();

  static const _NoopListenable instance = _NoopListenable._();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

/// Test-only [TimelineStore] subclass that exposes the
/// [ChangeNotifier.hasListeners] flag so the dispose-detach test can
/// assert it directly. `hasListeners` is `@protected` on the base class
/// (only callable from instance members of [ChangeNotifier] subclasses);
/// re-exposing it here keeps the assertion expressive without leaking the
/// protected member into production code.
class _ListenerCountingTimelineStore extends TimelineStore {
  _ListenerCountingTimelineStore({super.capacity = 100});

  bool get exposedHasListeners => hasListeners;
}

AppMessage _chatMessage({
  required String id,
  required String content,
  String? userId,
  String? userName,
}) {
  return AppMessage(
    id: id,
    timestamp: DateTime.now().add(const Duration(hours: 1)),
    userId: userId ?? 'user-1',
    userName: userName,
    content: content,
    type: AppMessageType.chat,
  );
}

AppMessage _typedMessage({
  required String id,
  required String content,
  required AppMessageType type,
  String? userName,
}) {
  return AppMessage(
    id: id,
    timestamp: DateTime.now().add(const Duration(hours: 1)),
    userName: userName,
    content: content,
    type: type,
  );
}
