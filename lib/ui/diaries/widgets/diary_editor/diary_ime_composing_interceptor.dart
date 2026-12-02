import 'dart:async';

import 'package:appflowy_editor/appflowy_editor.dart' as af;
import 'package:flutter/services.dart';

/// 组字期间的光标位置：插入按输入法报的位置走，落字后把光标摆到组字末尾。
///
/// 为什么需要：fcitx5 + Rime（Wayland 上）组字时把光标报在组字区间**起点**
/// （`selection == composing.start`），上游有两处后果：
///
/// 1. `onInsert` 用 `editorState.selection.startIndex` 当插入位置，第二个字母
///    就被塞到组字串前面：`ni` 变 `in`、`nihao` 变 `haoni`。正文和输入法模型
///    一旦不一致，上游 `_attachTextInputService` 会回推 `setEditingState` 让
///    输入法重放组字，表现为重复出字（上游 issue #1250 / #696 同一机制）。
/// 2. 落字后的 `afterSelection` 也取输入法报的位置，光标就停在拼音最前面，
///    要等确认上屏才跳到后面。
///
/// 对应的两步：
///
/// - 插入前把光标挪到 delta 报的 `insertionOffset`，再交回上游（返回 false），
///   插入位置就对了。`afterSelection` 仍由上游设成输入法报的位置，与输入法
///   模型保持一致。
/// - 落字后（`apply` 里有 await，要等这一轮微任务跑完）把光标挪到组字区间
///   末尾，只在上游确实把它设成组字起点时才动手。
///
/// 两次挪光标都带 [af.selectionExtraInfoDoNotAttachTextService]，让选区变化
/// 不触发上游回推编辑值——组字期间推回编辑值正是要避免的动作。组字报在末尾
/// 的输入法、以及组字结束后的普通输入与确认上屏（composing 折叠或无效）
/// 一律不动，行为与改前一致。
class DiaryImeComposingInterceptor
    extends af.AppFlowyKeyboardServiceInterceptor {
  /// 连打时每键都会排一次光标修正，只让最新那次生效。
  int _composingEndSeq = 0;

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
    // 替换（确认上屏、组字区间变短）按 `replacedRange` 定位，不需要挪光标，
    // 但组字中同样要把光标摆到组字末尾。
    _alignCaret(editorState, replacement, null);
    return false;
  }

  /// [target] 为 null 表示这次不是插入，不需要按 delta 挪光标。
  void _alignCaret(
    af.EditorState editorState,
    TextEditingDelta delta,
    int? target,
  ) {
    final composing = delta.composing;
    if (!composing.isValid || composing.isCollapsed) {
      // 组字结束：恢复上游对编辑值的回推。
      final info = editorState.selectionExtraInfo;
      if (info?.containsKey(af.selectionExtraInfoDoNotAttachTextService) ??
          false) {
        editorState.selectionExtraInfo = null;
      }
      return;
    }
    // 组字期间不回推编辑值：整段组字都由输入法自己维护。
    editorState.selectionExtraInfo = {
      ...?editorState.selectionExtraInfo,
      af.selectionExtraInfoDoNotAttachTextService: true,
    };
    if (target != null) {
      final selection = editorState.selection;
      if (selection != null && selection.isCollapsed) {
        final node = editorState.getNodeAtPath(selection.start.path);
        final nodeDelta = node?.delta;
        if (node != null &&
            nodeDelta != null &&
            target >= 0 &&
            target <= nodeDelta.length &&
            target != selection.start.offset) {
          _moveCaret(editorState, node.path, target);
        }
      }
    }
    _scheduleCaretToComposingEnd(editorState, composing);
  }

  void _moveCaret(af.EditorState editorState, af.Path path, int offset) {
    // `updateSelectionWithReason` 在非 uiEvent 时不完成 future，这里不等它。
    unawaited(
      editorState.updateSelectionWithReason(
        af.Selection.collapsed(af.Position(path: path, offset: offset)),
        extraInfo: {af.selectionExtraInfoDoNotAttachTextService: true},
      ),
    );
  }

  /// 落字后把光标从组字起点挪到组字末尾。
  void _scheduleCaretToComposingEnd(
    af.EditorState editorState,
    TextRange composing,
  ) {
    final path = editorState.selection?.start.path;
    if (path == null) {
      return;
    }
    final seq = ++_composingEndSeq;
    Future<void>.delayed(Duration.zero, () {
      if (seq != _composingEndSeq || editorState.isDisposed) {
        return;
      }
      final selection = editorState.selection;
      if (selection == null || !selection.isCollapsed) {
        return;
      }
      if (!selection.start.path.equals(path)) {
        return;
      }
      // 上游把它设成组字起点才由这里纠正；别人挪过光标就不动。
      if (selection.start.offset != composing.start) {
        return;
      }
      final node = editorState.getNodeAtPath(path);
      final nodeDelta = node?.delta;
      if (node == null ||
          nodeDelta == null ||
          composing.end > nodeDelta.length) {
        return;
      }
      _moveCaret(editorState, node.path, composing.end);
    });
  }
}
