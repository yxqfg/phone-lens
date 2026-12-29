// 需求 1.3.8: 工作标签页右上角连接徽标 —— 活动连接为远程类(remote /
// 虚拟网 virtualNet)且已连接时显示「远程已连接」;普通局域网仍是「已连接」。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/camera_socket.dart' show LensLinkState;
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/features/work/work_screen.dart';

void main() {
  tearDown(() {
    globalWorkLink.value = LensLinkState.disconnected;
  });

  Future<LensStore> makeStore() async {
    // workBeta 显式关:WorkScreen.initState 的 work.attach 会直接 detach 返回,
    // 不起真实 WebSocket(有 server 记录时默认开 workBeta 会发起连接并挂
    // 定时器导致测试报 timersPending)。会话列表/右上角徽标与开关无关,照常渲染。
    SharedPreferences.setMockInitialValues(<String, Object>{
      'lens.workBeta': false,
    });
    return LensStore(await SharedPreferences.getInstance());
  }

  PairedServer server({
    required String id,
    String host = 'lens.example.com',
    String scheme = 'https',
    String transport = 'remote',
    bool virtual = false,
  }) => PairedServer(
    id: id,
    name: 'pc',
    host: host,
    port: 443,
    deviceId: 'dev-$id',
    deviceName: 'p',
    deviceModel: 'm',
    token: 'tok',
    scheme: scheme,
    transport: transport,
    virtual: virtual,
  );

  Future<void> pumpWork(WidgetTester tester, LensStore store) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('远程连接已连接 → 显示「远程已连接」', (tester) async {
    final store = await makeStore();
    await store.addServer(server(id: 'r1'));
    await pumpWork(tester, store);
    globalWorkLink.value = LensLinkState.connected;
    await tester.pump();
    expect(find.text('远程已连接'), findsOneWidget);
    expect(find.text('已连接'), findsNothing);
  });

  testWidgets('虚拟网连接(transport=lan, virtualNet)已连接 → 也显示「远程已连接」', (tester) async {
    final store = await makeStore();
    await store.addServer(
      server(
        id: 'v1',
        host: '10.144.144.10',
        scheme: 'http',
        transport: 'lan',
        virtual: true,
      ),
    );
    await pumpWork(tester, store);
    globalWorkLink.value = LensLinkState.connected;
    await tester.pump();
    expect(find.text('远程已连接'), findsOneWidget);
  });

  testWidgets('普通局域网连接已连接 → 仍显示「已连接」', (tester) async {
    final store = await makeStore();
    await store.addServer(
      server(
        id: 'l1',
        host: '192.168.1.20',
        scheme: 'http',
        transport: 'lan',
      ),
    );
    await pumpWork(tester, store);
    globalWorkLink.value = LensLinkState.connected;
    await tester.pump();
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('远程已连接'), findsNothing);
  });

  testWidgets('远程连接未连接/连接中不显示「远程已连接」', (tester) async {
    final store = await makeStore();
    await store.addServer(server(id: 'r2'));
    await pumpWork(tester, store);
    expect(find.text('未连接'), findsOneWidget);
    globalWorkLink.value = LensLinkState.connecting;
    await tester.pump();
    expect(find.text('连接中'), findsOneWidget);
    expect(find.text('远程已连接'), findsNothing);
  });
}
