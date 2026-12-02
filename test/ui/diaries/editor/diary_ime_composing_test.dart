import 'dart:convert';

import 'package:appflowy_editor/appflowy_editor.dart' as af;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:node_diary/core/services/diary_typography.dart';
import 'package:node_diary/l10n/app_localizations.dart';
import 'package:node_diary/ui/diaries/controllers/diary_editor_controller.dart';
import 'package:node_diary/ui/diaries/models/diary_code_block/diary_code_block_style.dart';
import 'package:node_diary/ui/diaries/providers/diary_code_block_style_provider.dart';
import 'package:node_diary/ui/diaries/viewmodels/diary_text_appearance.dart';
import 'package:node_diary/ui/diaries/widgets/diary_editor/diary_editor.dart';

import '../../../support/expressive_test_theme.dart';

/// 输入法组字（拼音）在正文里不该重复出字：每次按键只把组字区间换成新的
/// 拼音，确认时整段换成汉字；组字期间输入连接与正文组件都不该被重建。
///
/// 编辑值与 `NonDeltaTextInputService` 一致：正文前垫一个空格占位，组字
/// 区间与光标都按占位后的偏移算。这里自己维护输入法那边的编辑值——真机上
/// 那份由引擎保存，应用只在编辑值变化时才推回去。

DiaryEditorController _document(List<Map<String, Object?>> blocks) {
  final controller = DiaryEditorController.fromContent(
    jsonEncode({
      'document': {'type': 'page', 'children': blocks},
    }),
  );
  addTearDown(controller.dispose);
  return controller;
}

Map<String, Object?> _block(String type, String text) => {
  'type': type,
  'data': {
    'delta': [
      if (text.isNotEmpty) {'insert': text},
    ],
  },
};

Future<void> _focus(
  WidgetTester tester,
  DiaryEditorController controller,
  af.Selection selection,
) async {
  final focus = FocusNode();
  addTearDown(focus.dispose);
  controller.select(selection);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [diaryCodeBlockStyleProvider.overrideWith(() => _CodeStyle())],
      child: MaterialApp(
        theme: expressiveTestTheme(Brightness.light),
        locale: const Locale('zh'),
        localizationsDelegates: const [
          ...AppLocalizations.localizationsDelegates,
          af.AppFlowyEditorLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: DiaryEditor(
            controller: controller,
            appearance: const DiaryTextAppearance(
              typography: DiaryTypography(),
            ),
            focusNode: focus,
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  focus.requestFocus();
  await tester.pumpAndSettle();
}

/// 输入法这一侧的编辑值（引擎保存的那份）。
class _Ime {
  _Ime(this.tester, {this.caretAtComposingStart = false}) {
    final state = tester.testTextInput.editingState!;
    value = TextEditingValue(
      text: state['text'] as String,
      selection: TextSelection.collapsed(offset: state['selectionBase'] as int),
    );
  }

  final WidgetTester tester;

  /// fcitx5 + Rime 在 Wayland 上的行为：组字期间光标停在组字区间**起点**，
  /// 而不是末尾（见 appflowy_editor#1250）。
  final bool caretAtComposingStart;

  late TextEditingValue value;

  TextRange get _composing =>
      value.composing.isValid ? value.composing : TextRange.empty;

  /// 组字：把当前组字区间（没有就插在光标处）换成 [pinyin]。
  Future<void> compose(String pinyin) async {
    final start = _composing.isValid ? _composing.start : value.selection.start;
    final end = _composing.isValid ? _composing.end : start;
    value = TextEditingValue(
      text: value.text.replaceRange(start, end, pinyin),
      selection: TextSelection.collapsed(
        offset: caretAtComposingStart ? start : start + pinyin.length,
      ),
      composing: TextRange(start: start, end: start + pinyin.length),
    );
    tester.testTextInput.updateEditingValue(value);
    await tester.pumpAndSettle();
  }

  /// 整段改写组字区间（双拼的组字串会被反复改写：变长、变短、换字符）。
  Future<void> setPreedit(String preedit) async {
    final start = _composing.isValid ? _composing.start : value.selection.start;
    final end = _composing.isValid ? _composing.end : start;
    value = TextEditingValue(
      text: value.text.replaceRange(start, end, preedit),
      selection: TextSelection.collapsed(
        offset: caretAtComposingStart ? start : start + preedit.length,
      ),
      composing: TextRange(start: start, end: start + preedit.length),
    );
    tester.testTextInput.updateEditingValue(value);
    await tester.pumpAndSettle();
  }

  /// fcitx5 组字期间还会单独发非文本更新：正文与组字区间不变，只把光标
  /// 报回组字区间起点（引擎每次移动光标都会发一条）。
  Future<void> reportCaret() async {
    final composing = _composing;
    if (!composing.isValid) {
      return;
    }
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: value.text,
        selection: TextSelection.collapsed(offset: composing.start),
        composing: composing,
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 确认：组字区间换成 [hanzi]，组字状态清空。上屏后光标在汉字后面
  /// （真机上 fcitx5 上屏会把光标放到新字之后，不会留在原位）。
  Future<void> commit(String hanzi) async {
    final start = _composing.isValid ? _composing.start : value.selection.start;
    final end = _composing.isValid ? _composing.end : start;
    value = TextEditingValue(
      text: value.text.replaceRange(start, end, hanzi),
      selection: TextSelection.collapsed(offset: start + hanzi.length),
    );
    tester.testTextInput.updateEditingValue(value);
    await tester.pumpAndSettle();
  }
}

void main() {
  testWidgets('composing pinyin never lands in the body twice', (tester) async {
    final controller = _document([_block('paragraph', '')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0])),
    );
    final ime = _Ime(tester);

    for (final pinyin in ['n', 'ni', 'nih', 'niha', 'nihao']) {
      await ime.compose(pinyin);
      expect(controller.plainText, pinyin, reason: '组字期间正文里是拼音');
      expect(controller.state.selection?.start.offset, pinyin.length);
    }
    await ime.commit('你好');
    expect(controller.plainText, '你好');

    // 接着组第二个词：从确认后的光标继续。
    for (final pinyin in ['m', 'ma']) {
      await ime.compose(pinyin);
    }
    await ime.commit('吗');
    expect(controller.plainText, '你好吗');
    expect(tester.takeException(), isNull);
  });

  testWidgets('composing pinyin mid-paragraph keeps surrounding text', (
    tester,
  ) async {
    final controller = _document([_block('paragraph', '开头结尾')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0], offset: 2)),
    );
    final ime = _Ime(tester);
    for (final pinyin in ['n', 'ni']) {
      await ime.compose(pinyin);
    }
    await ime.commit('你');
    expect(controller.plainText, '开头你结尾');
    expect(tester.takeException(), isNull);
  });

  // fcitx5（Rime 引擎）在 Wayland 上组字时把光标报在组字区间起点。上游按
  // editorState.selection 插入，第二个字母会被塞到组字串前面（haoni），
  // 正文与输入法模型不一致后上游回推 setEditingState，输入法重放导致重复
  // 出字（见 appflowy_editor#1250）。
  testWidgets('caret at composing start keeps pinyin in order', (tester) async {
    final controller = _document([_block('paragraph', '')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0])),
    );
    final ime = _Ime(tester, caretAtComposingStart: true);
    final pushesBefore = _editingStatePushes(tester);
    final caretRectsBefore = _caretRectReports(tester);

    for (final pinyin in ['n', 'ni', 'nih', 'niha', 'nihao']) {
      await ime.compose(pinyin);
      expect(controller.plainText, pinyin, reason: '拼音顺序不能被打乱');
      expect(
        controller.state.selection?.start.offset,
        pinyin.length,
        reason: '光标停在拼音末尾，不能停在最前面',
      );
      // 输入法随后把光标报回组字起点，也不能把光标拽回去。
      await ime.reportCaret();
      expect(controller.plainText, pinyin);
      expect(
        controller.state.selection?.start.offset,
        pinyin.length,
        reason: '非文本更新不能把光标拽回拼音最前面',
      );
    }
    // 组字期间回推编辑值会把输入法的组字状态冲掉，下一键重放就是重复出字。
    expect(
      _editingStatePushes(tester),
      pushesBefore,
      reason: '组字期间不能回推 setEditingState',
    );
    expect(
      _caretRectReports(tester),
      greaterThan(caretRectsBefore),
      reason: '组字期间要上报光标矩形，否则候选面板跑到窗口左上角',
    );
    await ime.commit('你好');
    expect(controller.plainText, '你好');
    expect(tester.takeException(), isNull);
  });

  // 小鹤双拼：组字串由键位转换而来，会被反复改写（变长、变短、换字符），
  // 且 fcitx5 仍把光标报在组字起点。每条改写都不能打乱顺序或重复出字。
  testWidgets('double pinyin preedit keeps order while it shrinks', (
    tester,
  ) async {
    final controller = _document([_block('paragraph', '')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0])),
    );
    final ime = _Ime(tester, caretAtComposingStart: true);
    final pushesBefore = _editingStatePushes(tester);

    // n → ni → ni h → ni hao：双拼按两键一个音节转换。
    for (final preedit in ['n', 'ni', 'ni h', 'ni hao']) {
      await ime.setPreedit(preedit);
      expect(controller.plainText, preedit);
      expect(controller.state.selection?.start.offset, preedit.length);
      await ime.reportCaret();
      expect(controller.plainText, preedit);
      expect(controller.state.selection?.start.offset, preedit.length);
    }
    // 回退一个键位：组字串变短，光标仍要停在末尾。
    await ime.setPreedit('ni h');
    expect(controller.plainText, 'ni h');
    expect(controller.state.selection?.start.offset, 4);
    // 再补回来，然后确认上屏。
    await ime.setPreedit('ni hao');
    expect(controller.plainText, 'ni hao');
    expect(controller.state.selection?.start.offset, 6);
    await ime.commit('你好');
    expect(controller.plainText, '你好');
    expect(
      _editingStatePushes(tester),
      pushesBefore,
      reason: '组字期间不能回推 setEditingState',
    );
    expect(tester.takeException(), isNull);
  });

  // 上屏之后按退格要能删字：组字期间挪光标用的标记不能留到组字结束之后，
  // 否则上游 `_onSelectionChanged` 一直早退，编辑值再也不同步。
  testWidgets('backspace deletes after committing', (tester) async {
    final controller = _document([_block('paragraph', '')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0])),
    );
    final ime = _Ime(tester, caretAtComposingStart: true);
    for (final pinyin in ['n', 'ni', 'nih', 'niha', 'nihao']) {
      await ime.compose(pinyin);
      await ime.reportCaret();
    }
    await ime.commit('你好');
    expect(controller.plainText, '你好');

    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(controller.plainText, '你', reason: '上屏后退格要能删字');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();
    expect(controller.plainText, '');
    expect(tester.takeException(), isNull);
  });

  // 同一台机器在段中组字：光标停在组字起点时也不能把字母插到前一个字前面。
  testWidgets('caret at composing start mid-paragraph keeps order', (
    tester,
  ) async {
    final controller = _document([_block('paragraph', '开头结尾')]);
    await _focus(
      tester,
      controller,
      af.Selection.collapsed(af.Position(path: [0], offset: 2)),
    );
    final ime = _Ime(tester, caretAtComposingStart: true);
    for (final pinyin in ['n', 'ni', 'nin']) {
      await ime.compose(pinyin);
      expect(controller.plainText, '开头$pinyin结尾');
      expect(
        controller.state.selection?.start.offset,
        2 + pinyin.length,
        reason: '光标停在拼音末尾，不能停在最前面',
      );
      await ime.reportCaret();
      expect(controller.plainText, '开头$pinyin结尾');
      expect(
        controller.state.selection?.start.offset,
        2 + pinyin.length,
        reason: '非文本更新不能把光标拽回拼音最前面',
      );
    }
    await ime.commit('您');
    expect(controller.plainText, '开头您结尾');
    expect(tester.takeException(), isNull);
  });
}

/// 应用上报给输入法的光标矩形次数。
int _caretRectReports(WidgetTester tester) => tester.testTextInput.log
    .where((call) => call.method == 'TextInput.setCaretRect')
    .length;

/// 应用回推给输入法的编辑值次数（`setEditingState`）。
int _editingStatePushes(WidgetTester tester) => tester.testTextInput.log
    .where((call) => call.method == 'TextInput.setEditingState')
    .length;

class _CodeStyle extends DiaryCodeBlockStyleNotifier {
  @override
  DiaryCodeBlockStyle build() => DiaryCodeBlockStyle.defaults;
}
