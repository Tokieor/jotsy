import 'dart:async';

import 'package:appflowy_editor/appflowy_editor.dart' as af;
import 'package:flutter/services.dart';

/// 组字期间把光标摆到输入法报告的位置，避免上游按旧光标插入。
///
/// 为什么需要：fcitx5 + Rime（Wayland 上）组字时把光标报在组字区间**起点**
/// （`selection == composing.start`），而上游 `onInsert` 用
/// `editorState.selection.startIndex` 当插入位置，第二个字母就被塞到组字串
/// 前面：`ni` 变成 `in`、`nihao` 变成 `haoni`。正文和输入法模型一旦不一致，
/// 上游 `_attachTextInputService` 会回推 `setEditingState` 让输入法重放组字，
/// 表现为重复出字（上游 issue #1250 / #696 是同一机制）。
///
/// 这里只做一件事：插入前把光标挪到 delta 报告的 `insertionOffset`，再交回
/// 上游（返回 false），插入位置就对了。`afterSelection` 仍由上游设成输入法
/// 报告的位置，与输入法模型保持一致。挪光标时带
/// [af.selectionExtraInfoDoNotAttachTextService]，让这次选区变化不触发上游
/// 回推编辑值——组字期间推回编辑值正是要避免的动作。
///
/// 光标本来就等于 `insertionOffset` 时（组字报在末尾的输入法，以及组字结束
/// 后的普通输入）一律不动，行为与改前完全一致；组字结束时清掉上面那个标记，
/// 恢复上游正常的编辑值回推。
class DiaryImeComposingInterceptor
    extends af.AppFlowyKeyboardServiceInterceptor {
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
    // 替换（确认上屏、组字区间变短）按 `replacedRange` 定位，不需要挪光标；
    // 只在这里判断组字是否结束，结束就恢复上游对编辑值的回推。
    _alignCaret(editorState, replacement, null);
    return false;
  }

  /// [target] 为 null 表示这次不是插入，只看组字是否结束。
  void _alignCaret(
    af.EditorState editorState,
    TextEditingDelta delta,
    int? target,
  ) {
    final composing = delta.composing;
    final composingActive = composing.isValid && !composing.isCollapsed;
    if (!composingActive) {
      if (editorState.selectionExtraInfo?.containsKey(
            af.selectionExtraInfoDoNotAttachTextService,
          ) ??
          false) {
        editorState.selectionExtraInfo = null;
      }
      return;
    }
    if (target == null) {
      return;
    }
    final selection = editorState.selection;
    if (selection == null || !selection.isCollapsed) {
      return;
    }
    final node = editorState.getNodeAtPath(selection.start.path);
    final delta0 = node?.delta;
    if (node == null || delta0 == null) {
      return;
    }
    if (target < 0 ||
        target > delta0.length ||
        target == selection.start.offset) {
      return;
    }
    // `updateSelectionWithReason` 在非 uiEvent 时不完成 future，这里不等它。
    unawaited(
      editorState.updateSelectionWithReason(
        af.Selection.collapsed(af.Position(path: node.path, offset: target)),
        extraInfo: {af.selectionExtraInfoDoNotAttachTextService: true},
      ),
    );
  }
}
