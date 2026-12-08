/// 网络视频内嵌封面提取与磁盘缓存服务（WebDAV / SMB / FTP）。
///
/// - **MKV / WEBM**：用 [MkvCoverExtractor] 走 Range 请求只读文件头与
///   `Attachments` 区块，提取内嵌封面图（不下整片）；若无附件封面，可在
///   首次播放时调用 [saveScreenshotCover] 由 `libmpv` 截帧回填。
/// - **MP4 / M4V / MOV**：走本地回环代理 + iOS 原生 `AVURLAsset`
///   （HTTP Range 只读 `moov` 元数据抠 `artwork` 内嵌封面，无图时抓帧）。
/// - **缓存目录**：`<Caches>/webdav_covers/<sha1>.jpg`，跨重启持久保留。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:moumou/services/device_services.dart';
import 'package:moumou/services/network/mkv_cover_extractor.dart';
import 'package:moumou/services/network/network_client_factory.dart';
import 'package:moumou/services/network/network_connection_settings.dart';
import 'package:moumou/services/network/network_repository.dart';
import 'package:moumou/utils/network_mime_types.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class NetworkCoverService extends ChangeNotifier {
  static final NetworkCoverService instance = NetworkCoverService._();
  NetworkCoverService._();

  static const int _maxConcurrent = 2;

  Directory? _cacheDir;
  final Map<String, String?> _memoryCache = {};
  final Map<String, Future<String?>> _inFlight = {};
  final Queue<Completer<void>> _waiters = Queue();
  int _activeCount = 0;

  String _cacheKey(int connectionId, String remotePath) =>
      '$connectionId|$remotePath';

  Future<Directory> _ensureCacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final base = await getApplicationCacheDirectory();
    final dir = Directory(p.join(base.path, 'webdav_covers'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cacheDir = dir;
    return dir;
  }

  Future<File> _cacheFileFor(int connectionId, String remotePath) async {
    final dir = await _ensureCacheDir();
    final hash = sha1.convert(utf8.encode(_cacheKey(connectionId, remotePath)));
    return File(p.join(dir.path, '$hash.jpg'));
  }

  /// 同步读取内存缓存（供卡片首帧零闪烁展示）
  String? cachedPathSync(int connectionId, String remotePath) =>
      _memoryCache[_cacheKey(connectionId, remotePath)];

  /// 获取或按需提取远端视频封面，返回本地缓存文件路径（无封面返回 null）。
  Future<String?> resolveCover(int connectionId, String remotePath) {
    final key = _cacheKey(connectionId, remotePath);
    if (_memoryCache.containsKey(key)) {
      return Future.value(_memoryCache[key]);
    }
    final existing = _inFlight[key];
    if (existing != null) return existing;

    final future = _resolveInternal(connectionId, remotePath, key);
    _inFlight[key] = future;
    return future.whenComplete(() => _inFlight.remove(key));
  }

  /// 播放页兜底回填：对没有内嵌附件的 MKV，播放时截一帧写入封面缓存。
  Future<void> saveScreenshotCover(
    int connectionId,
    String remotePath,
    Uint8List bytes,
  ) async {
    if (bytes.length < 256) return;
    final key = _cacheKey(connectionId, remotePath);
    try {
      final file = await _cacheFileFor(connectionId, remotePath);
      if (await file.exists() && await file.length() > 256) {
        _memoryCache[key] = file.path;
        return;
      }
      await file.writeAsBytes(bytes, flush: true);
      _memoryCache[key] = file.path;
      notifyListeners();
    } catch (_) {}
  }

  Future<String?> _resolveInternal(
    int connectionId,
    String remotePath,
    String key,
  ) async {
    try {
      final file = await _cacheFileFor(connectionId, remotePath);
      if (await file.exists() && await file.length() > 64) {
        _memoryCache[key] = file.path;
        return file.path;
      }

      await _acquireSlot();
      try {
        // 拿到并发槽后再查一次磁盘（可能刚好被播放页写入）
        if (await file.exists() && await file.length() > 64) {
          _memoryCache[key] = file.path;
          return file.path;
        }

        await NetworkConnectionSettings.instance.ensureLoaded();
        final conn = NetworkConnectionSettings.instance.byId(connectionId);
        if (conn == null) {
          _memoryCache[key] = null;
          return null;
        }

        final lower = remotePath.toLowerCase();
        String? savedPath;

        if (lower.endsWith('.mkv') ||
            lower.endsWith('.mka') ||
            lower.endsWith('.webm')) {
          final client = createNetworkClient(conn);
          try {
            await client.connect().timeout(const Duration(seconds: 10));
            final bytes = await MkvCoverExtractor.extract(client, remotePath);
            if (bytes != null && bytes.length > 64) {
              await file.writeAsBytes(bytes, flush: true);
              savedPath = file.path;
            }
          } finally {
            await client.disconnect();
          }
        } else if (Platform.isIOS &&
            (lower.endsWith('.mp4') ||
                lower.endsWith('.m4v') ||
                lower.endsWith('.mov'))) {
          final url = await NetworkRepository.instance.playbackUrl(
            conn,
            remotePath,
            mimeType: networkMimeTypeForFileName(remotePath) ?? 'video/mp4',
          );
          try {
            final ok = await DeviceServices.extractRemoteCover(url, file.path);
            if (ok && await file.exists() && await file.length() > 64) {
              savedPath = file.path;
            }
          } finally {
            await NetworkRepository.instance.releasePlayback(url);
          }
        }

        _memoryCache[key] = savedPath;
        if (savedPath != null) notifyListeners();
        return savedPath;
      } finally {
        _releaseSlot();
      }
    } catch (_) {
      _memoryCache[key] = null;
      return null;
    }
  }

  Future<void> _acquireSlot() async {
    if (_activeCount < _maxConcurrent) {
      _activeCount++;
      return;
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    await completer.future;
  }

  void _releaseSlot() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _activeCount = (_activeCount - 1).clamp(0, _maxConcurrent);
    }
  }
}
