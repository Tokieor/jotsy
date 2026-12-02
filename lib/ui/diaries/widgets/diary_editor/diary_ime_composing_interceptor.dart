import 'dart:async';

import 'package:appflowy_editor/appflowy_editor.dart' as af;
import 'package:flutter/services.dart';

/// 组字（拼音）期间让正文、光标、候选面板都跟着输入法走。
///
/// 背景：fcitx5 + Rime 在 Wayland 上组字时把光标报在组字区间**起点**
/// （`selection == composing.start`），上游 `appflowy_editor` 有三处后果：
///
/// 1. `onInsert` 用 `editorState.selection.startIndex` 当插入位置，第二个字母
///    就被塞到组字串前面：`ni` 变 `in`、`nihao` 变 `haoni`。正文与输入法模型
///    一旦不一致，后续 delta 全落在错的位置，表现为重复出字（上游 #1250 / #696）。
/// 2. 落字后的 `afterSelection` 也取输入法报的位置，光标停在拼音最前面，要等
///    确认上屏才跳到后面。
/// 3. Linux 的 `onNonTextUpdate` 无条件把光标设成输入法报的位置，组字期间每次
///    非文本更新都把光标按回拼音最前面。
///
/// 因此这里做三件事，都只改光标与插入位置，不碰文档内容：
///
/// - 插入前把光标挪到 delta 报的 `insertionOffset`，再交回上游（返回 false），
///   插入位置就对了。
/// - 落字后（`apply` 里有 await，要等这一轮微任务跑完）把光标摆到组字区间末尾。
/// - 组字期间跳过会把自己拽回组字起点的非文本更新。
///
/// 注意**不能**给选区变化挂 `selectionExtraInfoDoNotAttachTextService`：上游
/// `_onSelectionChanged` 会在带这个标记时整段早退，连 `_updateCaretPosition`
/// 都不跑，输入法收不到光标矩形就把候选面板摆到窗口左上角。
///
/// 组字报在末尾的输入法、以及组字结束后的普通输入与确认上屏（composing 折叠
/// 或无效）一律不动，行为与改前一致。
class DiaryImeComposingInterceptor
    extends af.AppFlowyKeyboardServiceInterceptor {
  /// 连打时每键都会排一次光标修正，只让最新那次生效。
  int _caretSeq = 0;

  /// 上一次组字落在哪个节点，用来判断输入法报的光标是不是同一段组字。
  af.Path? _composingPath;

  @override
  Future<bool> interceptInsert(
    TextEditingDeltaInsertion insertion,
    af.EditorState editorState,
    List<af.CharacterShortcutEvent> characterShortcutEvents,
  ) async {
    _alignCaret(editorState, insertion, insertion.insertionOffset);
    return false;
  }

  @override
  Future<bool> interceptReplace(
    TextEditingDeltaReplacement replacement,
    af.EditorState editorState,
    List<af.CharacterShortcutEvent> characterShortcutEvents,
  ) async {
    // 替换（确认上屏、组字区间变短）按 `replacedRange` 定位，插入位置本来就
    // 正确，只需要在组字中把光标摆到末尾。
    _alignCaret(editorState, replacement, null);
    return false;
  }

  @override
  Future<bool> interceptNonTextUpdate(
    TextEditingDeltaNonTextUpdate nonTextUpdate,
    af.EditorState editorState,
    List<af.CharacterShortcutEvent> characterShortcutEvents,
  ) async {
    final composing = nonTextUpdate.composing;
    if (!composing.isValid || composing.isCollapsed) {
      return false;
    }
    final path = _composingPath;
    final selection = editorState.selection;
    if (path == null ||
        selection == null ||
        !selection.isCollapsed ||
        !selection.start.path.equals(path)) {
      return false;
    }
    // 光标已经在组字末尾，输入法却报回组字起点：跳过上游这次挪动（返回 true
    // 会让上游不应用这条 delta），否则每收一次非文本更新光标就被拽回最前面。
    if (selection.start.offset != composing.end ||
        nonTextUpdate.selection.start == selection.start.offset) {
      return false;
    }
    return true;
  }

  /// [target] 为 null 表示这次不是插入，不需要按 delta 挪光标。
  void _alignCaret(
    af.EditorState editorState,
    TextEditingDelta delta,
    int? target,
  ) {
    final composing = delta.composing;
    if (!composing.isValid || composing.isCollapsed) {
      _composingPath = null;
      return;
    }
    final selection = editorState.selection;
    if (selection == null || !selection.isCollapsed) {
      return;
    }
    final node = editorState.getNodeAtPath(selection.start.path);
    final nodeDelta = node?.delta;
    if (node == null || nodeDelta == null) {
      return;
    }
    _composingPath = node.path;
    if (target != null &&
        target >= 0 &&
        target <= nodeDelta.length &&
        target != selection.start.offset) {
      _moveCaret(editorState, node.path, target);
    }
    _scheduleCaretToComposingEnd(editorState, node.path, composing);
  }

  void _moveCaret(af.EditorState editorState, af.Path path, int offset) {
    // `updateSelectionWithReason` 在非 uiEvent 时不完成 future，这里不等它。
    unawaited(
      editorState.updateSelectionWithReason(
        af.Selection.collapsed(af.Position(path: path, offset: offset)),
      ),
    );
  }

  /// 落字后把光标从组字起点挪到组字末尾。
  void _scheduleCaretToComposingEnd(
    af.EditorState editorState,
    af.Path path,
    TextRange composing,
  ) {
    final seq = ++_caretSeq;
    Future<void>.delayed(Duration.zero, () {
      if (seq != _caretSeq || editorState.isDisposed) {
        return;
      }
      final selection = editorState.selection;
      if (selection == null ||
          !selection.isCollapsed ||
          !selection.start.path.equals(path)) {
        return;
      }
      // 上游把它设成组字起点才由这里纠正；别人挪过光标就不动。
      if (selection.start.offset != composing.start) {
        return;
      }
      final nodeDelta = editorState.getNodeAtPath(path)?.delta;
      if (nodeDelta == null || composing.end > nodeDelta.length) {
        return;
      }
      _moveCaret(editorState, path, composing.end);
    });
  }
}
