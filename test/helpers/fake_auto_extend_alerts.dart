import 'package:comerune/application/broadcast/auto_extend_background.dart';

/// Records the notifications instead of showing them.
class FakeAutoExtendAlerts implements AutoExtendAlerts {
  FakeAutoExtendAlerts({this.isEnabled = true});

  bool isEnabled;
  final List<({String title, String text, bool isProblem})> shown =
      <({String title, String text, bool isProblem})>[];
  int cancelCount = 0;

  @override
  Future<bool> areEnabled() async => isEnabled;

  @override
  Future<void> show({
    required String title,
    required String text,
    required bool isProblem,
  }) async => shown.add((title: title, text: text, isProblem: isProblem));

  @override
  Future<void> cancel() async => cancelCount += 1;
}
