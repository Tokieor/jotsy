import 'package:appflowy_editor/appflowy_editor.dart' as af;
import 'package:flutter/scheduler.dart';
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
/// 做法：插入前把光标挪到 delta 报的 `insertionOffset`，然后**盯着选区**——
/// 组字期间只要光标落回组字起点，就把它摆回组字区间末尾。两件事都不碰文档
/// 内容，组字报在末尾的输入法、组字结束后的普通输入与确认上屏一律不动。
///
/// 两个上游细节决定了这里怎么写：
///
/// - 挪光标必须带 [af.selectionExtraInfoDoNotAttachTextService]。组字期间
///   让上游回推 `setEditingState`（`_attachTextInputService`）会把输入法的
///   组字状态冲掉，下一键就重放，表现为重复出字。
/// - 带了这个标记，上游 `_onSelectionChanged` 会整段早退，**`_updateCaretPosition`
///   也不再跑**，输入法收不到光标矩形就把候选面板摆到窗口左上角。所以光标
///   矩形要在这里自己上报（[TextInputService.updateCaretPosition]），逻辑与
///   上游 `_updateCaretPosition` 一致。
class DiaryImeComposingInterceptor
    extends af.AppFlowyKeyboardServiceInterceptor {
  af.EditorState? _editorState;

  /// 当前组字落在哪个节点、哪一段；组字结束时清空。
  af.Path? _composingPath;
  TextRange _composing = TextRange.empty;

  /// 挪光标会触发选区通知，通知里又可能挪一次，用这个挡住重入。
  bool _pinning = false;

  /// 光标矩形按帧合并上报，避免一键多报让输入法面板抖动。
  bool _caretReportScheduled = false;
  af.Path? _lastReportedPath;
  int? _lastReportedOffset;

  /// 上游 `_bind` 时调用：接管组字期间的光标位置。
  void bind(af.EditorState editorState) {
    if (identical(_editorState, editorState)) {
      return;
    }
    unbind();
    _editorState = editorState;
    editorState.selectionNotifier.addListener(_onSelectionChanged);
  }

  void unbind() {
    _editorState?.selectionNotifier.removeListener(_onSelectionChanged);
    _editorState = null;
    _composingPath = null;
    _composing = TextRange.empty;
    _lastReportedPath = null;
    _lastReportedOffset = null;
  }

  @override
  Future<bool> interceptInsert(
    TextEditingDeltaInsertion insertion,
    af.EditorState editorState,
    List<af.CharacterShortcutEvent> characterShortcutEvents,
  ) async {
    _trackComposing(editorState, insertion);
    // 只有组字中的插入才需要按输入法报的位置对齐；多行上屏、普通输入走
    // 上游自己的插入点（多行上屏会拆块，坐标与这里不是同一套）。
    if (_composingPath != null) {
      _alignInsertionOffset(editorState, insertion.insertionOffset);
      _scheduleCaretReport(editorState);
    }
    return false;
  }

  @override
  Future<bool> interceptDelete(
    TextEditingDeltaDeletion deletion,
    af.EditorState editorState,
  ) async {
    // 组字区间变短（双拼回退、候选变化）也要跟上，否则这里记的末尾偏右，
    // 挪光标会挪到拼音后面去。
    _trackComposing(editorState, deletion);
    if (_composingPath != null) {
      _scheduleCaretReport(editorState);
    }
    return false;
  }

  @override
  Future<bool> interceptReplace(
    TextEditingDeltaReplacement replacement,
    af.EditorState editorState,
    List<af.CharacterShortcutEvent> characterShortcutEvents,
  ) async {
    // 替换（确认上屏、组字区间变短）按 `replacedRange` 定位，插入位置本来就
    // 正确，只需要记录组字区间。
    _trackComposing(editorState, replacement);
    if (_composingPath != null) {
      _scheduleCaretReport(editorState);
    }
    return false;
  }

  /// 记录这次 delta 的组字区间；组字结束时清掉。
  void _trackComposing(af.EditorState editorState, TextEditingDelta delta) {
    final composing = delta.composing;
    if (!composing.isValid || composing.isCollapsed) {
      _composingPath = null;
      _composing = TextRange.empty;
      _leaveComposing(editorState);
      return;
    }
    final path = editorState.selection?.start.path;
    if (path == null) {
      return;
    }
    _composingPath = path;
    _composing = composing;
    // 组字期间一律按住 attach：上游每次选区变化都会 `setEditingState` 回推
    // 编辑值，输入法收到自己的值会重画候选面板，表现为每按一键闪一下。
    _holdAttach(editorState);
  }

  /// 组字结束后的收尾：撤掉「不回推编辑值」的标记，并清掉输入服务里残留的
  /// 组字范围。
  ///
  /// 后者是必须的：上游 `_onKeyEvent` 见到 `composingTextRange` 非空就把按键
  /// 全部交给输入法，而 `_updateComposing` 在组字结束时只会得到
  /// `TextRange(start: 旧start, end: -1)`（既不等于 `TextRange.empty`，也不
  /// 合法），退格因此被吞掉、删不了字。
  void _leaveComposing(af.EditorState editorState) {
    final extraInfo = editorState.selectionExtraInfo;
    if (extraInfo != null &&
        extraInfo.containsKey(af.selectionExtraInfoDoNotAttachTextService)) {
      final rest = {...extraInfo}
        ..remove(af.selectionExtraInfoDoNotAttachTextService);
      editorState.selectionExtraInfo = rest.isEmpty ? null : rest;
    }
    final service = editorState.service.keyboardService;
    // ignore: invalid_use_of_visible_for_testing_member
    if (service is! af.KeyboardServiceWidgetState) {
      return;
    }
    final composing = service.textInputService.composingTextRange;
    // 组字结束时上游 `_updateComposing` 留下的是 `TextRange(start: 旧start,
    // end: -1)`：既不等于 `TextRange.empty` 也不合法，`_onKeyEvent` 见到它
    // 非空就把按键全交给输入法，退格/方向键因此失灵。
    if (composing != null && composing != TextRange.empty) {
      service.textInputService.clearComposingTextRange();
    }
  }

  /// 上游按 `editorState.selection` 插入，这里先把光标对齐到输入法报的位置。
  void _alignInsertionOffset(af.EditorState editorState, int target) {
    final selection = editorState.selection;
    if (selection == null || !selection.isCollapsed) {
      return;
    }
    final nodeDelta = editorState.getNodeAtPath(selection.start.path)?.delta;
    if (nodeDelta == null ||
        target < 0 ||
        target > nodeDelta.length ||
        target == selection.start.offset) {
      return;
    }
    _pinCaret(editorState, selection.start.path, target);
  }

  void _onSelectionChanged() {
    if (_pinning) {
      return;
    }
    final editorState = _editorState;
    final path = _composingPath;
    final composing = _composing;
    if (editorState == null) {
      return;
    }
    if (path == null || !composing.isValid || composing.isCollapsed) {
      // 组字已经结束：恢复正常上报，否则上游会一直早退。
      _leaveComposing(editorState);
      return;
    }
    final selection = editorState.selection;
    if (selection == null ||
        !selection.isCollapsed ||
        !selection.start.path.equals(path)) {
      return;
    }
    // 上游按输入法报的位置把光标停在组字起点：摆回组字末尾。
    if (selection.start.offset != composing.start) {
      return;
    }
    final nodeDelta = editorState.getNodeAtPath(path)?.delta;
    if (nodeDelta == null || composing.end > nodeDelta.length) {
      return;
    }
    _pinCaret(editorState, path, composing.end);
  }

  /// 组字期间按住 attach：不回推编辑值，也不让上游重画输入上下文。
  void _holdAttach(af.EditorState editorState) {
    if (editorState.selectionExtraInfo?[af
            .selectionExtraInfoDoNotAttachTextService] ==
        true) {
      return;
    }
    editorState.selectionExtraInfo = {
      ...?editorState.selectionExtraInfo,
      af.selectionExtraInfoDoNotAttachTextService: true,
    };
  }

  /// 光标矩形每帧最多上报一次：一键多报会让输入法面板反复重排。
  void _scheduleCaretReport(af.EditorState editorState) {
    if (_caretReportScheduled) {
      return;
    }
    _caretReportScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _caretReportScheduled = false;
      final state = _editorState;
      final path = _composingPath;
      if (state == null || path == null || state.isDisposed) {
        return;
      }
      final selection = state.selection;
      if (selection == null) {
        return;
      }
      // 光标没动就不用重报，避免无谓的输入法重排。
      if (_lastReportedPath != null &&
          _lastReportedOffset == selection.end.offset &&
          path.equals(_lastReportedPath!)) {
        return;
      }
      _lastReportedPath = path;
      _lastReportedOffset = selection.end.offset;
      _reportCaretRect(state, path);
    });
  }

  /// 挪光标（不回推编辑值）并补报光标矩形，让候选面板跟着光标走。
  void _pinCaret(af.EditorState editorState, af.Path path, int offset) {
    _pinning = true;
    try {
      editorState.selectionExtraInfo = {
        ...?editorState.selectionExtraInfo,
        af.selectionExtraInfoDoNotAttachTextService: true,
      };
      editorState.selection = af.Selection.collapsed(
        af.Position(path: path, offset: offset),
      );
    } finally {
      _pinning = false;
    }
    _scheduleCaretReport(editorState);
  }

  /// 上游 `KeyboardServiceWidgetState._updateCaretPosition` 的等价实现。
  void _reportCaretRect(af.EditorState editorState, af.Path path) {
    final service = editorState.service.keyboardService;
    final selection = editorState.selection;
    final node = editorState.getNodeAtPath(path);
    // 上游没有公开取 TextInputService 的入口，光标矩形只能经这个状态上报
    // （与它自己的 `_updateCaretPosition` 同一条路径）。
    // ignore: invalid_use_of_visible_for_testing_member
    if (service is! af.KeyboardServiceWidgetState ||
        selection == null ||
        node == null) {
      return;
    }
    final renderBox = node.renderBox;
    final selectable = node.selectable;
    if (renderBox == null || selectable == null) {
      return;
    }
    final rect = selectable.getCursorRectInPosition(
      selection.end,
      shiftWithBaseOffset: true,
    );
    if (rect == null) {
      return;
    }
    service.textInputService.updateCaretPosition(
      renderBox.size,
      renderBox.getTransformTo(null),
      rect,
    );
  }
}
