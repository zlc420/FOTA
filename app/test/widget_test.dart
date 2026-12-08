import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fota_app/app.dart';
import 'package:fota_app/core/storage/replay_store.dart';
import 'package:fota_app/core/storage/settings_store.dart';
import 'package:fota_app/services/router/transfer_router.dart';

void main() {
  testWidgets('FotaApp renders Scheme A dual-card home page, settings sheet, and history page', (tester) async {
    final router = TransferRouter(
      settingsStore: InMemorySettingsStore(),
      replayStore: InMemoryReplayStore(),
      autoStart: false,
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(FotaApp(router: router));
    await tester.pump();

    expect(find.text('FOTA 隔空传送'), findsOneWidget);
    expect(find.text('隔空快传'), findsOneWidget);
    expect(find.text('我的设备'), findsOneWidget);
    expect(find.text('选择文件'), findsOneWidget);
    expect(find.text('发送剪贴板'), findsOneWidget);
    expect(find.text('改名'), findsOneWidget);
    // Removed old status header badges and inline home preferences card:
    expect(find.text('未配对'), findsNothing);
    expect(find.text('云端不可用'), findsNothing);
    expect(find.text('剪贴板自动同步'), findsNothing);

    // Settings open from the AppBar settings icon button:
    await tester.tap(find.byKey(const ValueKey('appbar_settings_btn')));
    await tester.pumpAndSettle();
    expect(find.text('剪贴板自动同步'), findsOneWidget);
    expect(find.text('开机自启动'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('记录'));
    await tester.pumpAndSettle();
    expect(find.text('暂无隔空传送记录'), findsOneWidget);
  });
}
