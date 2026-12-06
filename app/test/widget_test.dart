import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/router/transfer_router.dart';

void main() {
  testWidgets('FotaApp renders home, history, and structured pairing settings', (tester) async {
    final router = TransferRouter(
      settingsStore: InMemorySettingsStore(),
      replayStore: InMemoryReplayStore(),
      autoStart: false,
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(FotaApp(router: router));
    expect(find.text('FOTA 隔空传送'), findsOneWidget);
    expect(find.text('一键发送剪贴板'), findsOneWidget);

    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('暂无隔空传送记录'), findsOneWidget);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('复制配对邀请码'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('保存并应用'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('保存并应用'), findsOneWidget);
  });
}
