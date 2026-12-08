import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../../utils/app_logger.dart';

typedef DownloadProgressCallback =
    void Function(double progress, int receivedBytes, int totalBytes);

class ApkDownloadService {
  ApkDownloadService({
    http.Client? httpClient,
    Future<Directory> Function()? temporaryDirectoryProvider,
  }) : _client = httpClient ?? http.Client(),
       _temporaryDirectoryProvider =
           temporaryDirectoryProvider ?? getTemporaryDirectory;

  final http.Client _client;
  final Future<Directory> Function() _temporaryDirectoryProvider;
  static const MethodChannel _nativeChannel = MethodChannel(
    'com.example.dubagest/updater',
  );
  static const int _maxDownloadAttempts = 4;

  /// Vérifie si Android autorise DubaGest à installer des applications inconnues (Android 8.0+)
  Future<bool> canRequestPackageInstalls() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      final allowed = await _nativeChannel.invokeMethod<bool>(
        'canRequestPackageInstalls',
      );
      return allowed ?? true;
    } catch (e) {
      AppLogger.warning(
        'Erreur vérification permission installation: $e',
        tag: 'updater',
      );
      return true;
    }
  }

  /// Ouvre l'écran des paramètres système pour accorder l'autorisation d'installation
  Future<void> openInstallPermissionSettings() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _nativeChannel.invokeMethod('openInstallPermissionSettings');
    } catch (e) {
      AppLogger.warning(
        'Erreur ouverture réglages installation: $e',
        tag: 'updater',
      );
    }
  }

  /// Télécharge l'APK officiel, calcule son empreinte SHA-256 en continu, vérifie son intégrité
  /// et retourne le chemin absolu du fichier vérifié.
  Future<File> downloadAndVerifyApk({
    required String apkUrl,
    required String expectedSha256,
    required int expectedFileSize,
    required DownloadProgressCallback onProgress,
  }) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      throw UnsupportedError(
        'Le téléchargement d\'APK est réservé aux appareils Android.',
      );
    }

    final targetHash = expectedSha256.trim().toLowerCase();
    if (targetHash.isNotEmpty &&
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(targetHash)) {
      throw const FormatException(
        'Le manifeste contient une empreinte SHA-256 invalide.',
      );
    }
    if (expectedFileSize < 0) {
      throw const FormatException(
        'La taille de l\'APK dans le manifeste est invalide.',
      );
    }

    final cacheDir = await _temporaryDirectoryProvider();
    final cacheKey = sha256
        .convert(utf8.encode('$targetHash:$expectedFileSize'))
        .toString();
    final partialFile = File('${cacheDir.path}/dubagest_update_$cacheKey.part');
    final apkFile = File('${cacheDir.path}/dubagest_update_$cacheKey.apk');

    if (await _isVerifiedApk(apkFile, targetHash, expectedFileSize)) {
      return apkFile;
    }
    if (await apkFile.exists()) await apkFile.delete();

    for (var attempt = 0; attempt < _maxDownloadAttempts; attempt++) {
      try {
        if (await _isVerifiedApk(partialFile, targetHash, expectedFileSize)) {
          return await partialFile.rename(apkFile.path);
        }

        var receivedBytes = await partialFile.exists()
            ? await partialFile.length()
            : 0;
        if (expectedFileSize > 0 && receivedBytes >= expectedFileSize) {
          await partialFile.delete();
          receivedBytes = 0;
        }
        final response = await _sendFollowingRedirects(
          Uri.parse(apkUrl),
          receivedBytes,
        );

        if (receivedBytes > 0 && response.statusCode == 200) {
          await partialFile.delete();
          receivedBytes = 0;
        } else if (response.statusCode == 206) {
          _validatePartialResponse(response, receivedBytes, expectedFileSize);
        } else if (response.statusCode != 200) {
          throw _DownloadHttpException(response.statusCode);
        }

        final totalBytes = _responseTotalBytes(
          response,
          receivedBytes,
          expectedFileSize,
        );
        final sink = partialFile.openWrite(
          mode: receivedBytes > 0 ? FileMode.append : FileMode.write,
        );
        try {
          await for (final chunk in response.stream.timeout(
            const Duration(seconds: 45),
          )) {
            sink.add(chunk);
            receivedBytes += chunk.length;
            final progress = totalBytes > 0
                ? (receivedBytes / totalBytes).clamp(0.0, 1.0)
                : 0.0;
            onProgress(progress, receivedBytes, totalBytes);
          }
        } finally {
          await sink.flush();
          await sink.close();
        }

        final actualSize = await partialFile.length();
        if (actualSize == 0) {
          throw const FormatException('Le fichier téléchargé est vide.');
        }
        if (expectedFileSize > 0 && actualSize < expectedFileSize) {
          throw const _IncompleteDownloadException();
        }
        if (expectedFileSize > 0 && actualSize > expectedFileSize) {
          throw const FormatException(
            'La taille du fichier téléchargé ne correspond pas au manifeste.',
          );
        }

        final actualHash = await _fileSha256(partialFile);
        if (targetHash.isNotEmpty && actualHash != targetHash) {
          throw StateError(
            'L\'empreinte SHA-256 du fichier ne correspond pas au manifeste.',
          );
        }

        if (await apkFile.exists()) await apkFile.delete();
        final verifiedApk = await partialFile.rename(apkFile.path);
        AppLogger.info(
          'APK vérifié avec succès (SHA-256: $actualHash)',
          tag: 'updater',
        );
        return verifiedApk;
      } catch (error) {
        if (!_isRetryable(error) || attempt == _maxDownloadAttempts - 1) {
          if (!_isRetryable(error) && await partialFile.exists()) {
            await partialFile.delete();
          }
          rethrow;
        }

        AppLogger.warning(
          'Téléchargement interrompu, nouvel essai ${attempt + 2}/$_maxDownloadAttempts (${error.runtimeType}).',
          tag: 'updater',
        );
        await Future<void>.delayed(
          Duration(milliseconds: 500 * (1 << attempt)),
        );
      }
    }

    throw const HttpException('Le téléchargement de la mise à jour a échoué.');
  }

  Future<http.StreamedResponse> _sendFollowingRedirects(
    Uri initialUri,
    int offset,
  ) async {
    var currentUri = initialUri;
    const maxRedirects = 8;

    for (
      var redirectCount = 0;
      redirectCount <= maxRedirects;
      redirectCount++
    ) {
      final request = http.Request('GET', currentUri)
        ..followRedirects = false
        ..headers['User-Agent'] = 'DubaGest-Android-Updater'
        ..headers['Accept-Encoding'] = 'identity';
      if (offset > 0) request.headers['Range'] = 'bytes=$offset-';

      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 45));
      if (response.statusCode < 300 || response.statusCode >= 400) {
        return response;
      }

      final location = response.headers['location'];
      await response.stream.drain<void>();
      if (location == null || location.isEmpty) {
        throw const FormatException(
          'Le serveur a envoyé une redirection sans destination.',
        );
      }
      if (redirectCount == maxRedirects) {
        throw const HttpException('Nombre maximal de redirections dépassé.');
      }
      currentUri = currentUri.resolve(location);
    }

    throw const HttpException('Nombre maximal de redirections dépassé.');
  }

  void _validatePartialResponse(
    http.StreamedResponse response,
    int offset,
    int expectedFileSize,
  ) {
    final contentRange = response.headers['content-range'];
    final match = contentRange == null
        ? null
        : RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(contentRange);
    if (match == null || int.parse(match.group(1)!) != offset) {
      throw const FormatException(
        'Le serveur a répondu avec une plage de téléchargement invalide.',
      );
    }
    final total = int.tryParse(match.group(3)!);
    if (expectedFileSize > 0 && total != expectedFileSize) {
      throw const FormatException(
        'La taille du fichier ne correspond pas au manifeste.',
      );
    }
  }

  int _responseTotalBytes(
    http.StreamedResponse response,
    int offset,
    int expectedFileSize,
  ) {
    final contentRange = response.headers['content-range'];
    if (contentRange != null) {
      final match = RegExp(r'^bytes \d+-\d+/(\d+)$').firstMatch(contentRange);
      final total = match == null ? null : int.tryParse(match.group(1)!);
      if (total != null) return total;
    }
    return expectedFileSize > 0
        ? expectedFileSize
        : (response.contentLength ?? 0) + offset;
  }

  Future<bool> _isVerifiedApk(
    File file,
    String expectedHash,
    int expectedSize,
  ) async {
    if (!await file.exists()) return false;
    final size = await file.length();
    if (size == 0 || (expectedSize > 0 && size != expectedSize)) return false;
    if (expectedHash.isEmpty) return true;
    return await _fileSha256(file) == expectedHash;
  }

  Future<String> _fileSha256(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }

  bool _isRetryable(Object error) {
    if (error is SocketException ||
        error is TimeoutException ||
        error is http.ClientException ||
        error is _IncompleteDownloadException) {
      return true;
    }
    if (error is _DownloadHttpException) {
      return error.statusCode == 408 ||
          error.statusCode == 429 ||
          error.statusCode == 403 ||
          error.statusCode >= 500;
    }
    return false;
  }

  /// Déclenche l'installeur officiel Android pour appliquer la mise à jour par-dessus l'ancienne
  Future<bool> triggerInstall(File apkFile) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      final success = await _nativeChannel.invokeMethod<bool>('installApk', {
        'filePath': apkFile.path,
      });
      return success ?? false;
    } catch (e) {
      AppLogger.warning(
        'Erreur lors du déclenchement de l\'installation: $e',
        tag: 'updater',
      );
      rethrow;
    }
  }
}

class _DownloadHttpException implements Exception {
  const _DownloadHttpException(this.statusCode);

  final int statusCode;
}

class _IncompleteDownloadException implements Exception {
  const _IncompleteDownloadException();
}
