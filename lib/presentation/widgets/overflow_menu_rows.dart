import 'package:flutter/material.dart';

/// Visual row used inside AppBar overflow menu items. Factored out so the
/// leading-icon + label layout stays consistent across all entries and future
/// menu additions do not diverge.
///
/// Accessibility:
/// - [MergeSemantics] collapses the icon + label into a single semantic node
///   so screen readers announce the item once instead of reading the icon and
///   label as separate children.
/// - [Tooltip] satisfies the issue acceptance criterion of attaching a
///   tooltip to each menu entry (long-press on mobile, hover on desktop) and
///   also contributes an accessible hint on platforms that surface tooltips.
/// - [ExcludeSemantics] around the visual row avoids duplicate announcement
///   of the inner [Text] because the outer [Semantics.label] already carries
///   the spoken label.
class OverflowMenuRow extends StatelessWidget {
  const OverflowMenuRow({
    required this.icon,
    required this.label,
    this.enabled = true,
    this.labelColor,
  });

  final IconData icon;
  final String label;
  final bool enabled;

  /// Optional override for both the icon and the label text color. Used by
  /// the destructive "配信を終了" entry to render in
  /// `theme.colorScheme.error` so the row reads as destructive at a glance.
  /// When `null` the row inherits the default `PopupMenuItem` foreground.
  final Color? labelColor;

  @override
  Widget build(BuildContext context) {
    final Color? effectiveColor = enabled ? labelColor : null;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        child: Tooltip(
          message: label,
          child: ExcludeSemantics(
            child: Row(
              children: <Widget>[
                Icon(icon, color: effectiveColor),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(label, style: TextStyle(color: effectiveColor)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Issue #875: AppBar オーバーフローメニュー用のトグル行。`OverflowMenuRow`
/// と同じ余白を維持しつつ、左端のアイコン枠を空白で揃えて行末に [Switch] を
/// 配置する。[subtitle] はラベルの真下に、ラベルと左端をそろえて出し、
/// [Switch] はその 2 つを合わせた高さの中央に置く。タップは PopupMenuItem 全体に任せる
/// 設計のため、Switch 自体は [IgnorePointer] で包んで二重発火を防ぎ、
/// `onChanged: (_) {}` で disable 表示にしないダミーを与える。
///
/// Accessibility:
/// - [MergeSemantics] / [Semantics(toggled:)] で「ON / OFF のトグル可能
///   ボタン」と読み上げられるようにする。
/// - [Tooltip] でタッチ長押し / ホバー時にラベルを表示する。
/// - [ExcludeSemantics] で内部の [Text] / [Switch] の Semantics 重複を
///   防ぐ（外側の `Semantics.label` を一次情報源とする）。
/// - [subtitle] は独立したノードにしてから結合し、ラベルの後に読ませる。
class OverflowMenuToggleRow extends StatelessWidget {
  const OverflowMenuToggleRow({
    required this.label,
    required this.checked,
    required this.subtitle,
  });

  final String label;
  final bool checked;
  final Widget subtitle;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Semantics(
        button: true,
        toggled: checked,
        label: label,
        child: Tooltip(
          message: label,
          child: Row(
            children: <Widget>[
              // 既存メニュー項目の左端 Icon (24×24) と縦位置を揃える
              // ためのダミー領域。空欄で残しておき、Switch は行末に
              // 寄せる構成にする。
              const SizedBox(width: 24, height: 24),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    ExcludeSemantics(child: Text(label)),
                    Semantics(container: true, child: subtitle),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              ExcludeSemantics(
                child: IgnorePointer(
                  child: Switch(
                    value: checked,
                    // `onChanged: null` だと Switch が disabled 表示
                    // (薄色) になるため、ダミーで通常表示を維持する。
                    // タップは IgnorePointer で吸収され、上位の
                    // PopupMenuItem に伝播する。
                    onChanged: (_) {},
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
