import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:comerune/comment_speech/src/models/replace_rule.dart';
import 'package:comerune/domain/models/app_settings.dart';
import 'package:comerune/domain/models/ng_word_rule.dart';

void main() {
  group('AppSettings toJson/fromJson', () {
    test('roundtrip: export then import produces equivalent settings', () {
      const AppSettings original = AppSettings.defaults;
      final Map<String, dynamic> json = original.toJson();
      final AppSettings restored = AppSettings.fromJson(json);

      expect(restored.themeMode, original.themeMode);
      expect(restored.autoReadEnabled, original.autoReadEnabled);
      expect(restored.speechEngine, original.speechEngine);
      expect(restored.voicevoxSpeaker, original.voicevoxSpeaker);
      expect(restored.voicevoxSpeed, original.voicevoxSpeed);
      expect(restored.voicevoxPitch, original.voicevoxPitch);
      expect(restored.voicevoxIntonation, original.voicevoxIntonation);
      expect(restored.voicevoxVolume, original.voicevoxVolume);
      expect(restored.queueLimit, original.queueLimit);
      expect(restored.maxDelaySeconds, original.maxDelaySeconds);
      expect(restored.omitUrl, original.omitUrl);
      expect(restored.suppressDuplicate, original.suppressDuplicate);
      expect(restored.ngWords, original.ngWords);
      expect(restored.commentFontSize, original.commentFontSize);
      expect(restored.ngWordRules, original.ngWordRules);
      expect(restored.commentTwoLineEnabled, original.commentTwoLineEnabled);
      expect(
        restored.commentTwoLineMetaFontPercent,
        original.commentTwoLineMetaFontPercent,
      );
      expect(
        restored.commentZebraStripingEnabled,
        original.commentZebraStripingEnabled,
      );
      expect(restored.dictionaryRules, original.dictionaryRules);
      expect(restored.debugMode, original.debugMode);
    });

    test('roundtrip with non-default values', () {
      final AppSettings original = AppSettings.defaults.copyWith(
        themeMode: AppThemeMode.dark,
        autoReadEnabled: true,
        voicevoxSpeaker: 42,
        voicevoxSpeed: 1.5,
        ngWords: 'bad\nwords',
        commentFontSize: 24,
        pastCommentFetchCount: PastCommentFetchCount.all,
        commentTwoLineEnabled: true,
        commentTwoLineMetaFontPercent: 70,
        commentZebraStripingEnabled: true,
        debugMode: true,
        dictionaryRules: const <ReplaceRule>[
          ReplaceRule(pattern: 'test', replacement: 'replaced'),
        ],
      );

      final Map<String, dynamic> json = original.toJson();
      final AppSettings restored = AppSettings.fromJson(json);

      expect(restored.themeMode, AppThemeMode.dark);
      expect(restored.autoReadEnabled, isTrue);
      expect(restored.voicevoxSpeaker, 42);
      expect(restored.voicevoxSpeed, 1.5);
      expect(restored.ngWords, 'bad\nwords');
      expect(restored.commentFontSize, 24);
      expect(restored.pastCommentFetchCount, PastCommentFetchCount.all);
      expect(restored.commentTwoLineEnabled, isTrue);
      expect(restored.commentTwoLineMetaFontPercent, 70);
      expect(restored.commentZebraStripingEnabled, isTrue);
      expect(restored.debugMode, isTrue);
      expect(restored.dictionaryRules.length, 1);
      expect(restored.dictionaryRules.first.pattern, 'test');
    });

    test('roundtrip with androidTts engine and parameters', () {
      final AppSettings original = AppSettings.defaults.copyWith(
        speechEngine: SpeechEngine.androidTts,
        androidTtsSpeed: 1.5,
        androidTtsPitch: 0.8,
        androidTtsVolume: 0.6,
      );

      final Map<String, dynamic> json = original.toJson();
      final AppSettings restored = AppSettings.fromJson(json);

      expect(restored.speechEngine, SpeechEngine.androidTts);
      expect(restored.androidTtsSpeed, 1.5);
      expect(restored.androidTtsPitch, 0.8);
      expect(restored.androidTtsVolume, 0.6);
    });

    test('volume import keeps 0.0-3.0 and brings other values into range', () {
      for (final (num imported, double expected) in const <(num, double)>[
        (0, 0.0),
        (1.0, 1.0),
        (2.0, 2.0),
        (3.0, 3.0),
        (10, 3.0),
        (-1.0, 0.0),
      ]) {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'voicevoxVolume': imported,
          'androidTtsVolume': imported,
        });

        expect(result.voicevoxVolume, expected, reason: 'imported: $imported');
        expect(
          result.androidTtsVolume,
          expected,
          reason: 'imported: $imported',
        );
      }
    });

    test('import with missing androidTts fields uses defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'speechEngine': 'androidTts',
      });

      expect(result.speechEngine, SpeechEngine.androidTts);
      expect(result.androidTtsSpeed, AppSettings.defaults.androidTtsSpeed);
      expect(result.androidTtsPitch, AppSettings.defaults.androidTtsPitch);
      expect(result.androidTtsVolume, AppSettings.defaults.androidTtsVolume);
    });

    test('toSpeechSettings with androidTts engine sets correct engineType', () {
      final AppSettings settings = AppSettings.defaults.copyWith(
        autoReadEnabled: true,
        speechEngine: SpeechEngine.androidTts,
        androidTtsSpeed: 1.3,
        androidTtsPitch: 0.9,
        androidTtsVolume: 0.7,
      );

      final speechSettings = settings.toSpeechSettings();

      expect(speechSettings.enabled, isTrue);
      expect(speechSettings.engineType, SpeechEngineType.androidTts);
      expect(speechSettings.androidTtsSpeed, 1.3);
      expect(speechSettings.androidTtsPitch, 0.9);
      expect(speechSettings.androidTtsVolume, 0.7);
    });

    test('toSpeechSettings with voicevox engine sets correct engineType', () {
      final AppSettings settings = AppSettings.defaults.copyWith(
        autoReadEnabled: true,
        speechEngine: SpeechEngine.voicevox,
      );

      final speechSettings = settings.toSpeechSettings();

      expect(speechSettings.enabled, isTrue);
      expect(speechSettings.engineType, SpeechEngineType.voicevox);
    });

    test('import with old bouyomi engine falls back to voicevox', () {
      final AppSettings fromBouyomi = AppSettings.fromJson(<String, dynamic>{
        'speechEngine': 'bouyomi',
      });
      expect(fromBouyomi.speechEngine, SpeechEngine.voicevox);
    });

    test('import with unknown speechEngine string defaults to voicevox', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'speechEngine': 'unknownEngine',
      });
      expect(result.speechEngine, SpeechEngine.voicevox);
    });

    test('import with null speechEngine defaults to voicevox', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'speechEngine': null,
      });
      expect(result.speechEngine, SpeechEngine.voicevox);
    });

    test('toJson serializes androidTts engine as "androidTts"', () {
      final AppSettings settings = AppSettings.defaults.copyWith(
        speechEngine: SpeechEngine.androidTts,
      );
      final Map<String, dynamic> json = settings.toJson();
      expect(json['speechEngine'], 'androidTts');
    });

    test(
      'toSpeechSettings with autoReadEnabled=false disables all engines',
      () {
        final AppSettings androidTts = AppSettings.defaults.copyWith(
          autoReadEnabled: false,
          speechEngine: SpeechEngine.androidTts,
        );
        expect(androidTts.toSpeechSettings().enabled, isFalse);

        final AppSettings voicevox = AppSettings.defaults.copyWith(
          autoReadEnabled: false,
          speechEngine: SpeechEngine.voicevox,
        );
        expect(voicevox.toSpeechSettings().enabled, isFalse);
      },
    );

    test('roundtrip via JSON string', () {
      const AppSettings original = AppSettings.defaults;
      final String jsonString = const JsonEncoder.withIndent(
        '  ',
      ).convert(original.toJson());
      final AppSettings restored = AppSettings.fromJsonString(jsonString);

      expect(restored.themeMode, original.themeMode);
      expect(restored.voicevoxSpeaker, original.voicevoxSpeaker);
      expect(restored.debugMode, original.debugMode);
    });

    test('version field is included in export', () {
      final Map<String, dynamic> json = AppSettings.defaults.toJson();
      expect(json['_version'], AppSettings.settingsVersion);
      expect(json['_version'], 1);
    });

    test('import with missing fields uses defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        '_version': 1,
      });

      expect(result.themeMode, AppSettings.defaults.themeMode);
      expect(result.autoReadEnabled, AppSettings.defaults.autoReadEnabled);
      expect(result.voicevoxSpeaker, AppSettings.defaults.voicevoxSpeaker);
      expect(result.commentFontSize, AppSettings.defaults.commentFontSize);
      expect(
        result.commentTwoLineEnabled,
        AppSettings.defaults.commentTwoLineEnabled,
      );
      expect(
        result.commentTwoLineMetaFontPercent,
        AppSettings.defaults.commentTwoLineMetaFontPercent,
      );
      expect(
        result.commentZebraStripingEnabled,
        AppSettings.defaults.commentZebraStripingEnabled,
      );
      expect(result.dictionaryRules, AppSettings.defaults.dictionaryRules);
      expect(result.debugMode, AppSettings.defaults.debugMode);
    });

    test('import with empty map uses all defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{});
      expect(result.themeMode, AppSettings.defaults.themeMode);
      expect(result.voicevoxSpeed, AppSettings.defaults.voicevoxSpeed);
    });

    test('import clamps out-of-range commentFontSize', () {
      final AppSettings tooSmall = AppSettings.fromJson(<String, dynamic>{
        'commentFontSize': 1,
      });
      expect(tooSmall.commentFontSize, commentFontSizeMin);

      final AppSettings tooLarge = AppSettings.fromJson(<String, dynamic>{
        'commentFontSize': 200,
      });
      expect(tooLarge.commentFontSize, commentFontSizeMax);
    });

    test('import clamps out-of-range commentTwoLineMetaFontPercent', () {
      // Out-of-range values must clamp instead of triggering the
      // AppSettings constructor assert (which would crash import).
      final AppSettings tooSmall = AppSettings.fromJson(<String, dynamic>{
        'commentTwoLineMetaFontPercent': 1,
      });
      expect(
        tooSmall.commentTwoLineMetaFontPercent,
        commentTwoLineMetaFontPercentMin,
      );

      final AppSettings tooLarge = AppSettings.fromJson(<String, dynamic>{
        'commentTwoLineMetaFontPercent': 9999,
      });
      expect(
        tooLarge.commentTwoLineMetaFontPercent,
        commentTwoLineMetaFontPercentMax,
      );
    });

    test(
      'import with non-numeric commentTwoLineMetaFontPercent uses default',
      () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'commentTwoLineMetaFontPercent': 'not a number',
        });
        expect(
          result.commentTwoLineMetaFontPercent,
          AppSettings.defaults.commentTwoLineMetaFontPercent,
        );
      },
    );

    test('import with invalid dictionaryRules falls back to defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'dictionaryRules': 'not a list',
      });
      expect(result.dictionaryRules, AppSettings.defaults.dictionaryRules);
    });

    test(
      'import with malformed dictionaryRules items falls back to defaults',
      () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'dictionaryRules': <dynamic>[42, 'bad'],
        });
        expect(result.dictionaryRules, AppSettings.defaults.dictionaryRules);
      },
    );

    test('fromJsonString throws FormatException on invalid JSON', () {
      expect(
        () => AppSettings.fromJsonString('not json'),
        throwsFormatException,
      );
    });

    test('fromJsonString throws FormatException on JSON array', () {
      expect(
        () => AppSettings.fromJsonString('[1, 2, 3]'),
        throwsFormatException,
      );
    });

    test('ngWordRules roundtrip preserves pattern and enabled', () {
      final AppSettings original = AppSettings.defaults.copyWith(
        ngWordRules: const <NgWordRule>[
          NgWordRule(pattern: 'spam'),
          NgWordRule(pattern: 'disabled', enabled: false),
        ],
      );
      final Map<String, dynamic> json = original.toJson();
      final AppSettings restored = AppSettings.fromJson(json);

      expect(restored.ngWordRules.length, 2);
      expect(restored.ngWordRules[0].pattern, 'spam');
      expect(restored.ngWordRules[0].enabled, isTrue);
      expect(restored.ngWordRules[1].pattern, 'disabled');
      expect(restored.ngWordRules[1].enabled, isFalse);
    });

    test('import with invalid ngWordRules falls back to defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'ngWordRules': 'not a list',
      });
      expect(result.ngWordRules, AppSettings.defaults.ngWordRules);
    });

    test('import with malformed ngWordRules items falls back to defaults', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        'ngWordRules': <dynamic>[42, 'bad'],
      });
      expect(result.ngWordRules, AppSettings.defaults.ngWordRules);
    });

    test('unknown keys in JSON are ignored', () {
      final AppSettings result = AppSettings.fromJson(<String, dynamic>{
        '_version': 1,
        'unknownField': 'should be ignored',
        'anotherUnknown': 42,
      });
      expect(result.themeMode, AppSettings.defaults.themeMode);
    });

    group('favoriteUserIds export/import', () {
      test('toJson emits favoriteUserIds as a JSON array', () {
        final AppSettings settings = AppSettings.defaults.copyWith(
          favoriteUserIds: 'user-a\nuser-b\nuser-c',
        );
        final Map<String, dynamic> json = settings.toJson();
        expect(json['favoriteUserIds'], <String>['user-a', 'user-b', 'user-c']);
      });

      test('toJson emits empty array when favoriteUserIds is empty', () {
        final Map<String, dynamic> json = AppSettings.defaults.toJson();
        expect(json['favoriteUserIds'], const <String>[]);
      });

      test(
        'toJson strips blank lines and duplicates while preserving order',
        () {
          final AppSettings settings = AppSettings.defaults.copyWith(
            favoriteUserIds: '\nuser-a\n\n  user-b  \nuser-a\nuser-c\n',
          );
          final Map<String, dynamic> json = settings.toJson();
          expect(json['favoriteUserIds'], <String>[
            'user-a',
            'user-b',
            'user-c',
          ]);
        },
      );

      test(
        'fromJson accepts JSON array and joins with newlines internally',
        () {
          final AppSettings result = AppSettings.fromJson(<String, dynamic>{
            'favoriteUserIds': <String>['user-a', 'user-b'],
          });
          expect(result.favoriteUserIds, 'user-a\nuser-b');
          expect(result.favoriteUserIdSet, <String>{'user-a', 'user-b'});
        },
      );

      test('fromJson still accepts legacy newline-separated string format', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'favoriteUserIds': 'legacy-a\nlegacy-b',
        });
        expect(result.favoriteUserIds, 'legacy-a\nlegacy-b');
        expect(result.favoriteUserIdSet, <String>{'legacy-a', 'legacy-b'});
      });

      test('fromJson skips non-string items in the array', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'favoriteUserIds': <dynamic>['user-a', 42, null, 'user-b'],
        });
        expect(result.favoriteUserIdSet, <String>{'user-a', 'user-b'});
      });

      test(
        'fromJson trims whitespace and drops blank strings in the array',
        () {
          final AppSettings result = AppSettings.fromJson(<String, dynamic>{
            'favoriteUserIds': <String>['  user-a  ', '', '   ', 'user-b'],
          });
          expect(result.favoriteUserIdSet, <String>{'user-a', 'user-b'});
        },
      );

      test('fromJson falls back to default when field is missing', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{});
        expect(result.favoriteUserIds, AppSettings.defaults.favoriteUserIds);
      });

      test('fromJson falls back to default for unexpected types', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'favoriteUserIds': 42,
        });
        expect(result.favoriteUserIds, AppSettings.defaults.favoriteUserIds);
      });

      test('fromJson accepts legacy empty string as empty favoriteUserIds', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'favoriteUserIds': '',
        });
        expect(result.favoriteUserIds, '');
        expect(result.favoriteUserIdSet, isEmpty);
      });

      test('fromJson ignores nested/structured items in the array', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'favoriteUserIds': <dynamic>[
            'user-a',
            <String>['nested'],
            <String, dynamic>{'key': 'value'},
            'user-b',
          ],
        });
        expect(result.favoriteUserIdSet, <String>{'user-a', 'user-b'});
      });

      test('roundtrip preserves favoriteUserIds order', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          favoriteUserIds: 'user-1\nuser-2\nuser-3',
        );
        final AppSettings restored = AppSettings.fromJson(original.toJson());
        expect(restored.favoriteUserIds, 'user-1\nuser-2\nuser-3');
      });
    });

    group('playRemainingAfterEnded export/import (#739)', () {
      test('default value is true', () {
        expect(AppSettings.defaults.playRemainingAfterEnded, isTrue);
      });

      test('toJson emits the field', () {
        final Map<String, dynamic> json = AppSettings.defaults.toJson();
        expect(json['playRemainingAfterEnded'], isTrue);
      });

      test('roundtrip preserves the value', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          playRemainingAfterEnded: false,
        );
        final AppSettings restored = AppSettings.fromJson(original.toJson());
        expect(restored.playRemainingAfterEnded, isFalse);
      });

      test('old export without the key imports with the default (true) — '
          'backwards-compatible', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{});
        expect(result.playRemainingAfterEnded, isTrue);
      });

      test('non-bool value falls back to default', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'playRemainingAfterEnded': 'truthy',
        });
        expect(result.playRemainingAfterEnded, isTrue);
      });
    });

    group('duckOtherAudio export/import (#1014)', () {
      test('default is false (mix with other media, v1.3.0 behaviour)', () {
        expect(AppSettings.defaults.duckOtherAudio, isFalse);
      });

      test('toJson → fromJson round-trip preserves true', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          duckOtherAudio: true,
        );
        final Map<String, dynamic> json = original.toJson();
        expect(json['duckOtherAudio'], isTrue);
        expect(AppSettings.fromJson(json).duckOtherAudio, isTrue);
      });

      test('old export without the key imports with the default (false)', () {
        final AppSettings result = AppSettings.fromJsonString(
          '{"themeMode":"light"}',
        );
        expect(result.duckOtherAudio, isFalse);
      });

      test('non-bool value falls back to default', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'duckOtherAudio': 'yes',
        });
        expect(result.duckOtherAudio, isFalse);
      });

      test('toSpeechSettings forwards the value to the speech engine', () {
        expect(AppSettings.defaults.toSpeechSettings().duckOtherAudio, isFalse);
        expect(
          AppSettings.defaults
              .copyWith(duckOtherAudio: true)
              .toSpeechSettings()
              .duckOtherAudio,
          isTrue,
        );
      });
    });

    group('commentSortOrder export/import (#774)', () {
      test('default value is ascending', () {
        expect(
          AppSettings.defaults.commentSortOrder,
          CommentSortOrder.ascending,
        );
      });

      test('toJson emits the field as enum.name', () {
        final Map<String, dynamic> json = AppSettings.defaults.toJson();
        expect(json['commentSortOrder'], 'ascending');

        final Map<String, dynamic> descJson = AppSettings.defaults
            .copyWith(commentSortOrder: CommentSortOrder.descending)
            .toJson();
        expect(descJson['commentSortOrder'], 'descending');
      });

      test('roundtrip preserves descending', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          commentSortOrder: CommentSortOrder.descending,
        );
        final AppSettings restored = AppSettings.fromJson(original.toJson());
        expect(restored.commentSortOrder, CommentSortOrder.descending);
      });

      test('roundtrip preserves ascending', () {
        const AppSettings original = AppSettings.defaults;
        final AppSettings restored = AppSettings.fromJson(original.toJson());
        expect(restored.commentSortOrder, CommentSortOrder.ascending);
      });

      test('old export without the key falls back to ascending — '
          'backwards-compatible', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{});
        expect(result.commentSortOrder, AppSettings.defaults.commentSortOrder);
        expect(result.commentSortOrder, CommentSortOrder.ascending);
      });

      test('unknown string value falls back to default', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'commentSortOrder': 'sideways',
        });
        expect(result.commentSortOrder, AppSettings.defaults.commentSortOrder);
      });

      test('non-string value falls back to default', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'commentSortOrder': 42,
        });
        expect(result.commentSortOrder, AppSettings.defaults.commentSortOrder);
      });
    });

    // Issue #784: showCommentNo persistence and backward compatibility.
    group('showCommentNo (Issue #784)', () {
      test('default is false (existing users see no change)', () {
        expect(AppSettings.defaults.showCommentNo, isFalse);
      });

      test(
        'fromJson without showCommentNo key falls back to default (false)',
        () {
          final AppSettings restored = AppSettings.fromJson(
            <String, dynamic>{},
          );
          expect(restored.showCommentNo, AppSettings.defaults.showCommentNo);
          expect(restored.showCommentNo, isFalse);
        },
      );

      test('toJson → fromJson round-trip preserves true', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          showCommentNo: true,
        );
        final Map<String, dynamic> json = original.toJson();
        expect(json['showCommentNo'], isTrue);
        final AppSettings restored = AppSettings.fromJson(json);
        expect(restored.showCommentNo, isTrue);
      });

      test('toJson → fromJson round-trip preserves false', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          showCommentNo: false,
        );
        final Map<String, dynamic> json = original.toJson();
        expect(json['showCommentNo'], isFalse);
        final AppSettings restored = AppSettings.fromJson(json);
        expect(restored.showCommentNo, isFalse);
      });

      test('fromJson with non-bool showCommentNo falls back to default', () {
        final AppSettings result = AppSettings.fromJson(<String, dynamic>{
          'showCommentNo': 'yes',
        });
        expect(result.showCommentNo, AppSettings.defaults.showCommentNo);
      });

      test('fromJsonString with legacy JSON (no key) does not throw', () {
        const String legacyJson = '{"themeMode":"light"}';
        final AppSettings restored = AppSettings.fromJsonString(legacyJson);
        expect(restored.showCommentNo, AppSettings.defaults.showCommentNo);
      });
    });

    // Issue #875: autoExtendBroadcastEnabled persistence and backward
    // compatibility. PR1 only persists the toggle state — Timer behavior
    // is gated to PR2 (#876), but the import/export contract must be
    // stable across both PRs so the codec tests live with PR1.
    group('autoExtendBroadcastEnabled (Issue #875)', () {
      test('default is false (opt-in / no surprise auto extension)', () {
        expect(AppSettings.defaults.autoExtendBroadcastEnabled, isFalse);
      });

      test(
        'fromJson without autoExtendBroadcastEnabled key falls back to default (false)',
        () {
          final AppSettings restored = AppSettings.fromJson(
            <String, dynamic>{},
          );
          expect(
            restored.autoExtendBroadcastEnabled,
            AppSettings.defaults.autoExtendBroadcastEnabled,
          );
          expect(restored.autoExtendBroadcastEnabled, isFalse);
        },
      );

      test('toJson → fromJson round-trip preserves true', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          autoExtendBroadcastEnabled: true,
        );
        final Map<String, dynamic> json = original.toJson();
        expect(json['autoExtendBroadcastEnabled'], isTrue);
        final AppSettings restored = AppSettings.fromJson(json);
        expect(restored.autoExtendBroadcastEnabled, isTrue);
      });

      test('toJson → fromJson round-trip preserves false', () {
        final AppSettings original = AppSettings.defaults.copyWith(
          autoExtendBroadcastEnabled: false,
        );
        final Map<String, dynamic> json = original.toJson();
        expect(json['autoExtendBroadcastEnabled'], isFalse);
        final AppSettings restored = AppSettings.fromJson(json);
        expect(restored.autoExtendBroadcastEnabled, isFalse);
      });

      test(
        'fromJson with non-bool autoExtendBroadcastEnabled falls back to default',
        () {
          final AppSettings result = AppSettings.fromJson(<String, dynamic>{
            'autoExtendBroadcastEnabled': 'yes',
          });
          expect(
            result.autoExtendBroadcastEnabled,
            AppSettings.defaults.autoExtendBroadcastEnabled,
          );
        },
      );

      test('fromJsonString with legacy JSON (no key) does not throw', () {
        const String legacyJson = '{"themeMode":"light"}';
        final AppSettings restored = AppSettings.fromJsonString(legacyJson);
        expect(
          restored.autoExtendBroadcastEnabled,
          AppSettings.defaults.autoExtendBroadcastEnabled,
        );
      });
    });
  });
}
