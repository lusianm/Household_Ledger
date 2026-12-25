import 'package:chagok/app_controller.dart';
import 'package:chagok/data/ledger_store.dart';
import 'package:chagok/main.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _TemplateFilePicker extends FilePicker {
  ({String? name, List<String>? extensions, Uint8List? bytes})? saved;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saved = (name: fileName, extensions: allowedExtensions, bytes: bytes);
    return fileName;
  }
}

class _TemplateAssetBundle extends CachingAssetBundle {
  _TemplateAssetBundle(this.template);

  final ByteData template;

  @override
  Future<ByteData> load(String key) async =>
      key == 'assets/templates/transaction_review.xlsx'
      ? template
      : rootBundle.load(key);
}

void main() {
  late ByteData template;
  setUpAll(() async {
    template = await rootBundle.load(
      'assets/templates/transaction_review.xlsx',
    );
  });

  testWidgets('settings downloads the bundled import workbook', (tester) async {
    final store = LedgerStore.memory();
    addTearDown(store.close);
    final app = AppController(store, '.');
    app.initialize();
    addTearDown(app.dispose);
    final picker = _TemplateFilePicker();
    FilePicker.platform = picker;

    await tester.pumpWidget(
      DefaultAssetBundle(
        bundle: _TemplateAssetBundle(template),
        child: ChagokApp(app: app),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('더보기').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('설정').first);
    await tester.pumpAndSettle();

    final download = find.widgetWithText(OutlinedButton, '내역 양식 다운로드');
    final settingsList = find.byKey(const ValueKey('page/6/설정'));
    await tester.scrollUntilVisible(
      download.hitTestable(),
      280,
      scrollable: find
          .descendant(of: settingsList, matching: find.byType(Scrollable))
          .first,
    );
    await tester.pumpAndSettle();
    expect(download.hitTestable(), findsOneWidget);
    await tester.tap(download);
    await tester.pumpAndSettle();
    final save = picker.saved;
    expect(save, isNotNull);
    expect(save!.name, '차곡 내역 양식.xlsx');
    expect(save.extensions, ['xlsx']);
    expect(save.bytes!.take(4), [0x50, 0x4b, 0x03, 0x04]);
    expect(save.bytes, Uint8List.sublistView(template));
    expect(store.all('entry'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
