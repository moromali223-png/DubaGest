import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dubagest/core/updater/domain/services/apk_download_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _InterruptedDownloadClient extends http.BaseClient {
  _InterruptedDownloadClient(this.bytes);

  final List<int> bytes;
  int requestCount = 0;
  String? resumeRange;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requestCount++;
    if (requestCount == 1) {
      final stream = StreamController<List<int>>();
      scheduleMicrotask(() {
        stream
          ..add(bytes.take(4).toList())
          ..addError(http.ClientException('Connection closed'))
          ..close();
      });
      return http.StreamedResponse(
        stream.stream,
        200,
        contentLength: bytes.length,
      );
    }

    resumeRange = request.headers['range'];
    const offset = 4;
    return http.StreamedResponse(
      Stream.value(bytes.sublist(offset)),
      206,
      contentLength: bytes.length - offset,
      headers: {
        'content-range': 'bytes $offset-${bytes.length - 1}/${bytes.length}',
      },
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'reprend un téléchargement interrompu puis vérifie le fichier complet',
    () async {
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final tempDirectory = await Directory.systemTemp.createTemp(
        'dubagest-updater-test-',
      );
      addTearDown(() async {
        debugDefaultTargetPlatformOverride = previousPlatform;
        await tempDirectory.delete(recursive: true);
      });

      final bytes = List<int>.generate(10, (index) => index + 1);
      final expectedHash = sha256.convert(bytes).toString();
      final client = _InterruptedDownloadClient(bytes);
      final service = ApkDownloadService(
        httpClient: client,
        temporaryDirectoryProvider: () async => tempDirectory,
      );
      var lastReceivedBytes = 0;

      final apk = await service.downloadAndVerifyApk(
        apkUrl: 'https://example.com/update.apk',
        expectedSha256: expectedHash,
        expectedFileSize: bytes.length,
        onProgress: (progress, receivedBytes, totalBytes) =>
            lastReceivedBytes = receivedBytes,
      );

      expect(await apk.readAsBytes(), equals(bytes));
      expect(await apk.exists(), isTrue);
      expect(client.requestCount, equals(2));
      expect(client.resumeRange, equals('bytes=4-'));
      expect(lastReceivedBytes, equals(bytes.length));
    },
  );
}
