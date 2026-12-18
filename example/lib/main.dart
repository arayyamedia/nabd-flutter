// Nabd example: run with your app's values, e.g.
//   flutter run --dart-define=NABD_APP_ID=... --dart-define=NABD_ENDPOINT=https://push.trynabd.com \
//     --dart-define=FCM_PROJECT_ID=... --dart-define=FCM_APP_ID=... --dart-define=FCM_API_KEY=... --dart-define=FCM_SENDER_ID=...
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:nabd_flutter/nabd_flutter.dart';

const _appId = String.fromEnvironment('NABD_APP_ID');
const _endpoint = String.fromEnvironment(
  'NABD_ENDPOINT',
  defaultValue: 'https://push.trynabd.com',
);
const _fcmProject = String.fromEnvironment('FCM_PROJECT_ID');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (_appId.isNotEmpty) {
    await Nabd.init(
      appId: _appId,
      endpoint: _endpoint,
      debugLog: true,
      androidFirebase: _fcmProject.isEmpty
          ? null
          : const NabdAndroidFirebase(
              projectId: _fcmProject,
              appId: String.fromEnvironment('FCM_APP_ID'),
              apiKey: String.fromEnvironment('FCM_API_KEY'),
              senderId: String.fromEnvironment('FCM_SENDER_ID'),
            ),
    );
  }
  runApp(const ExampleApp());
}

class ExampleApp extends StatefulWidget {
  const ExampleApp({super.key});
  @override
  State<ExampleApp> createState() => _ExampleAppState();
}

class _ExampleAppState extends State<ExampleApp> {
  final _log = <String>[];
  StreamSubscription<NabdOpened>? _sub;

  @override
  void initState() {
    super.initState();
    if (_appId.isNotEmpty) {
      _sub = Nabd.onOpened.listen(
        (o) => _add('Opened ${o.messageId} ${o.actionId ?? ''} ${o.url ?? ''}'),
      );
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _add(String s) {
    if (mounted) setState(() => _log.insert(0, s));
  }

  Future<void> _run(String what, Future<Object?> Function() f) async {
    try {
      final r = await f();
      _add('$what: ${r ?? 'ok'}');
    } catch (e) {
      _add('$what failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('Nabd example')),
        body: _appId.isEmpty
            ? const Padding(
                padding: EdgeInsets.all(24),
                child: Text('Run with --dart-define=NABD_APP_ID=…'),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton(
                        onPressed: () => _run(
                          'Permission',
                          () async => (await Nabd.promptForPermission()).name,
                        ),
                        child: const Text('Allow notifications'),
                      ),
                      OutlinedButton(
                        onPressed: () =>
                            _run('Device', () async => Nabd.deviceId),
                        child: const Text('Device id'),
                      ),
                      OutlinedButton(
                        onPressed: () => _run(
                          'Tags',
                          () =>
                              Nabd.setTags({'example': '1'}).then((_) => null),
                        ),
                        child: const Text('Tag example=1'),
                      ),
                      OutlinedButton(
                        onPressed: () => _run(
                          'English',
                          () => Nabd.setLanguage('en').then((_) => null),
                        ),
                        child: const Text('English'),
                      ),
                      OutlinedButton(
                        onPressed: () => _run(
                          'Badge',
                          () => Nabd.clearBadge().then((_) => null),
                        ),
                        child: const Text('Clear badge'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  for (final l in _log)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(l),
                    ),
                ],
              ),
      ),
    );
  }
}
