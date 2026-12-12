/// 本地回环流代理：把远端文件转成 `127.0.0.1` 上的无凭据 loopback URL，
/// 供 mpv 播放（学习 mpvRx `NetworkStreamingProxy` 的思路）。
///
/// 每个注册流分配随机 capability token，凭据只存在于内存中、绝不进入 URL /
/// 播放列表 / 日志；token 可解析其下「兄弟路径」（HLS 分片等相对资源）。
/// 支持 GET / HEAD，处理 `Range` 分段请求与 seek。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:moumou/models/network_connection.dart';
import 'package:moumou/services/network/network_client.dart';
import 'package:moumou/services/network/network_client_factory.dart';
import 'package:moumou/services/network/network_streaming_proxy.dart';
import 'package:moumou/services/network/webdav_client.dart';
import 'package:moumou/utils/http_byte_range.dart';
import 'package:moumou/utils/network_mime_types.dart';
import 'package:moumou/utils/network_path.dart';
import 'package:path_provider/path_provider.dart';

class NetworkStreamingProxy {
  /// 默认用真实工厂；测试可注入假客户端。
  final NetworkClient Function(NetworkConnection) clientFactory;

  NetworkStreamingProxy({NetworkClient Function(NetworkConnection)? clientFactory})
      : clientFactory = clientFactory ?? createNetworkClient;

  static final NetworkStreamingProxy instance = NetworkStreamingProxy();

  String? lastUpstreamError;

  HttpServer? _server;

  /// 在飞的服务端 bind（并发注册共用，避免 bind 出两个 HttpServer，P2-23）。
  Future<HttpServer>? _bindFuture;

  final Map<String, _StreamEntry> _entries = {};
  final Random _random = Random.secure();

  /// 注册一个流并返回无凭据 loopback URL。
  ///
  /// ⚠️ **不要为了省流量去截短 `Range` 响应**（2026-09 实测教训）：读者（mpv /
  /// 抓帧引擎用的都是 FFmpeg 的 http 协议）会按自己的节奏大量小 seek，
  /// 把 `bytes=X-` 的响应截成一小段后它**不会顺着续读**，而是当成异常重新探测/
  /// 重试——结果是反复重读同一段、连文件都打不开、流量反而更高。想让某类读取少
  /// 花流量，只能从「少读几次」入手，不能从「单次少发几个字节」入手。
  Future<String> registerStream(
    NetworkConnection connection,
    String filePath, {
    int fileSize = -1,
    String mimeType = 'video/mp4',
  }) async {
    final server = await _ensureServer();
    lastUpstreamError = null;
    WebDavClient.lastDiagnostic = null;
    final path = NetworkPath.from(filePath);
    final token = _generateToken();
    _entries[token] = _StreamEntry(
      connection: connection,
      primaryPath: path,
      fileSize: fileSize,
      mimeType: sanitizeMimeType(mimeType),
    );
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: server.port,
      path: '/$token${path.value}',
    );
    return uri.toString();
  }

  /// 返回指定 loopback URL 对应流自注册以来已传输的字节数。
  /// URL 无法解析、或不是本代理注册的流时返回 null。
  int? downloadedBytesForUrl(String url) => _entryFor(url)?.downloadedBytes;

  /// 返回指定 URL 对应流「最近 1 秒」的真实下载速率（字节/秒）。
  /// 滑动窗口统计代理层实际传给 mpv 的字节，稳定性优于周期性差分。
  double? recentSpeedBytesPerSec(String url) =>
      _entryFor(url)?.recentSpeedBytesPerSec();

  _StreamEntry? _entryFor(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return null;
    return _entries[segments.first];
  }

  /// 释放指定 URL 对应的流（幂等）。
  Future<void> unregisterStream(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return;
    final entry = _entries.remove(segments.first);
    if (entry == null) return;
    await _closeEntry(entry);
  }

  /// 关闭代理并释放所有流（**仅测试用**：生产不调用——单例随进程存活，
  /// 释放后再次 register 会重新 bind；保留它是为了让测试之间不泄漏 HttpServer 端口）。
  @visibleForTesting
  Future<void> stop() async {
    final server = _server;
    _server = null;
    final entries = _entries.values.toList();
    _entries.clear();
    for (final e in entries) {
      await _closeEntry(e);
    }
    await server?.close(force: true);
  }

  Future<HttpServer> _ensureServer() {
    final existing = _server;
    if (existing != null) return Future.value(existing);
    // 并发注册**共用同一个在飞 bind**：旧实现两次并发调用会各 bind 一个
    // HttpServer，前一个的端口与 listen 订阅无人释放（进程级泄漏，P2-23）。
    return _bindFuture ??= _bindServer();
  }

  /// 探活本地代理端口：iOS 退后台挂起后系统可能回收监听 socket，
  /// 若端口已死则重建 HttpServer（保留已有 `_entries` token 映射）并返回新端口 URL。
  Future<String> refreshUrlIfDead(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host != '127.0.0.1') return url;
    final current = _server;
    if (current != null) {
      try {
        final probe = await Socket.connect(
          InternetAddress.loopbackIPv4,
          current.port,
          timeout: const Duration(milliseconds: 300),
        );
        probe.destroy();
        if (uri.port == current.port) return url;
        return uri.replace(port: current.port).toString();
      } catch (_) {
        appendDiagnosticLog('[proxy probe] port=${current.port} dead, rebinding');
        _server = null;
        unawaited(current.close(force: true).catchError((_) {}));
      }
    }
    final fresh = await _ensureServer();
    appendDiagnosticLog('[proxy rebind] oldPort=${uri.port} newPort=${fresh.port}');
    return uri.replace(port: fresh.port).toString();
  }

  Future<HttpServer> _bindServer() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen(
        _handle,
        onError: (Object e) {
          appendDiagnosticLog('[proxy server error] $e');
          if (identical(_server, server)) _server = null;
        },
        onDone: () {
          appendDiagnosticLog('[proxy server done] port=${server.port}');
          if (identical(_server, server)) _server = null;
        },
        cancelOnError: false,
      );
      _server = server;
      return server;
    } finally {
      // 成功后由 `_server` 兜底；失败也允许下次重试
      _bindFuture = null;
    }
  }

  String _generateToken() {
    String token;
    do {
      final bytes = List<int>.generate(24, (_) => _random.nextInt(256));
      token = base64Url.encode(bytes).replaceAll('=', '');
    } while (_entries.containsKey(token));
    return token;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final headOnly = request.method == 'HEAD';
    final route = _resolveToken(request);
    if (route == null) {
      appendDiagnosticLog('[resolveToken] 404 uri=${request.uri.path}');
      await _text(response, HttpStatus.notFound, 'Stream not found', headOnly);
      return;
    }
    final (entry, path) = route;

    if (request.method != 'GET' && request.method != 'HEAD') {
      response.headers.set('Allow', 'GET, HEAD');
      await _text(response, HttpStatus.methodNotAllowed, 'Method not allowed', headOnly);
      return;
    }

    try {
      final rangeHeader = request.headers.value('range');
      if (rangeHeader != null) {
        await _serveRangeMaybe(request, entry, path, rangeHeader);
      } else {
        await _serveFull(request, entry, path);
      }
    } catch (e) {
      // 不向响应泄露远端 URL、路径或异常细节；但记录到日志便于排查。
      appendDiagnosticLog('[handle] method=${request.method} path=${path.value} err=$e');
      debugPrint('[NetProxy] upstream 失败: $e');
      await _text(response, HttpStatus.internalServerError, 'Upstream stream failed', headOnly);
    }
  }

  /// 返回命中的 token → (entry, 规范化路径)；token 缺失返回 null。
  (_StreamEntry, NetworkPath)? _resolveToken(HttpRequest request) {
    final segments = request.uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return null;
    final entry = _entries[segments.first];
    if (entry == null) return null;

    NetworkPath path;
    if (segments.length == 1) {
      path = entry.primaryPath;
    } else {
      try {
        path = NetworkPath.from('/${segments.sublist(1).join('/')}');
      } catch (_) {
        return null;
      }
    }
    return (entry, path);
  }

  Future<void> _serveFull(
    HttpRequest request,
    _StreamEntry entry,
    NetworkPath path,
  ) async {
    final headOnly = request.method == 'HEAD';
    final response = request.response;

    final size = await _fileSize(entry, path);
    final mime = _mimeTypeFor(entry, path);

    if (headOnly && size < 0) {
      await _text(response, HttpStatus.serviceUnavailable, 'Upstream size unavailable', true);
      return;
    }
    if (headOnly) {
      response.statusCode = HttpStatus.ok;
      response.headers.set('Accept-Ranges', 'bytes');
      response.headers.contentType = _contentType(mime);
      response.headers.set('Content-Length', '$size');
      await response.close();
      return;
    }

    final initialStream = await _openOrNull(entry, path, 0);
    if (initialStream == null) {
      await _text(response, HttpStatus.serviceUnavailable, 'Upstream stream failed', false);
      return;
    }

    response.statusCode = HttpStatus.ok;
    response.headers.set('Accept-Ranges', 'bytes');
    response.headers.contentType = _contentType(mime);
    if (size >= 0) {
      response.contentLength = size;
    }
    await _pipeWithResume(
      response: response,
      entry: entry,
      path: path,
      startOffset: 0,
      targetLength: size >= 0 ? size : null,
      initialStream: initialStream,
      tag: 'serveFull',
    );
  }

  /// 分段响应（`Range: bytes=X-Y` / `bytes=X-` / `bytes=-N`）。
  Future<void> _serveRangeMaybe(
    HttpRequest request,
    _StreamEntry entry,
    NetworkPath path,
    String rangeHeader,
  ) async {
    final headOnly = request.method == 'HEAD';
    final response = request.response;
    final size = await _fileSize(entry, path);

    // 尺寸未知时无法分段：退化回完整流。
    if (size < 0) {
      await _serveFull(request, entry, path);
      return;
    }

    final range = HttpByteRange.parse(rangeHeader, size);
    if (range == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set('Content-Range', 'bytes */$size');
      response.headers.set('Accept-Ranges', 'bytes');
      await _text(response, HttpStatus.requestedRangeNotSatisfiable,
          'Requested range not satisfiable', headOnly,
          overrideStatus: true);
      return;
    }

    final mime = _mimeTypeFor(entry, path);
    if (headOnly) {
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('Accept-Ranges', 'bytes');
      response.headers.set('Content-Range', 'bytes ${range.start}-${range.endInclusive}/$size');
      response.contentLength = range.length;
      response.headers.contentType = _contentType(mime);
      await response.close();
      return;
    }

    // 先确认上游流打开成功再写 206 头，避免失败后 503 与已写头冲突。
    final initialStream = await _openOrNull(entry, path, range.start);
    if (initialStream == null) {
      await _text(response, HttpStatus.serviceUnavailable, 'Upstream stream failed', false);
      return;
    }

    response.statusCode = HttpStatus.partialContent;
    response.headers.set('Accept-Ranges', 'bytes');
    response.headers.set('Content-Range', 'bytes ${range.start}-${range.endInclusive}/$size');
    response.contentLength = range.length;
    response.headers.contentType = _contentType(mime);

    await _pipeWithResume(
      response: response,
      entry: entry,
      path: path,
      startOffset: range.start,
      targetLength: range.length,
      initialStream: initialStream,
      tag: 'serveRange($rangeHeader)',
    );
  }

  /// 透明断点续传转发：上游 WebDAV 中途断连 / 提前 EOF / 15s 无数据超时时，
  /// 按 `startOffset + sent` 自动重发 Range 续传，对 mpv 呈现为连续不断的本地流。
  Future<void> _pipeWithResume({
    required HttpResponse response,
    required _StreamEntry entry,
    required NetworkPath path,
    required int startOffset,
    required int? targetLength,
    required Stream<List<int>> initialStream,
    required String tag,
  }) async {
    const maxConsecutiveRetries = 5;
    const chunkIdleTimeout = Duration(seconds: 15);

    var clientClosed = false;
    unawaited(response.done.then((_) {
      clientClosed = true;
    }).catchError((_) {
      clientClosed = true;
    }));

    var sent = 0;
    var consecutiveFailures = 0;
    Stream<List<int>>? currentStream = initialStream;

    try {
      while (!clientClosed) {
        if (targetLength != null && sent >= targetLength) break;

        if (currentStream == null) {
          final nextOffset = startOffset + sent;
          currentStream = await _openOrNull(entry, path, nextOffset);
          if (currentStream == null) {
            consecutiveFailures++;
            if (consecutiveFailures > maxConsecutiveRetries || clientClosed) {
              appendDiagnosticLog(
                '[$tag resume-abort] path=${path.value} offset=$nextOffset failures=$consecutiveFailures',
              );
              break;
            }
            await Future<void>.delayed(
              Duration(milliseconds: 250 * consecutiveFailures),
            );
            continue;
          }
        }

        var gotDataThisAttempt = false;
        var streamError = false;
        try {
          final timed = currentStream.timeout(chunkIdleTimeout);
          await for (final chunk in timed) {
            if (clientClosed) break;
            if (chunk.isEmpty) continue;

            List<int> toWrite = chunk;
            if (targetLength != null) {
              final remaining = targetLength - sent;
              if (remaining <= 0) break;
              if (chunk.length > remaining) {
                toWrite = chunk.sublist(0, remaining);
              }
            }

            try {
              response.add(toWrite);
            } catch (_) {
              clientClosed = true;
              break;
            }
            sent += toWrite.length;
            entry.downloadedBytes += toWrite.length;
            entry._moments.add(
              _ByteMoment(DateTime.now().millisecondsSinceEpoch, toWrite.length),
            );
            gotDataThisAttempt = true;
            consecutiveFailures = 0;

            if (targetLength != null && sent >= targetLength) break;
          }
        } catch (e) {
          streamError = true;
          if (!clientClosed) {
            appendDiagnosticLog(
              '[$tag upstream-err] path=${path.value} offset=${startOffset + sent} err=$e',
            );
          }
        } finally {
          currentStream = null;
        }

        if (clientClosed) break;
        if (targetLength == null) {
          // 未知总长：无异常即为正常 EOF
          if (!streamError) break;
        } else if (sent >= targetLength) {
          break;
        }

        // 走到这里说明上游提前 EOF 或断连/超时，而下游 mpv 仍在等剩余字节
        if (!gotDataThisAttempt) {
          consecutiveFailures++;
        } else {
          consecutiveFailures = 1;
        }
        if (consecutiveFailures > maxConsecutiveRetries) {
          appendDiagnosticLog(
            '[$tag resume-exhausted] path=${path.value} sent=$sent target=$targetLength',
          );
          break;
        }
        await _dropClient(entry);
        appendDiagnosticLog(
          '[$tag resume] path=${path.value} nextOffset=${startOffset + sent} attempt=$consecutiveFailures',
        );
        await Future<void>.delayed(
          Duration(milliseconds: 200 * consecutiveFailures),
        );
      }
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<int> _fileSize(_StreamEntry entry, NetworkPath path) async {
    final known = entry.knownSizes[path];
    if (known != null) return known;
    final size = await _locked(entry, () async {
      // 复用到的死连接先丢弃重连一次（见 [_withReconnect]）
      final hadClient = entry.client != null;
      var value = await _probeSize(entry, path);
      if (value < 0 && hadClient) {
        await _dropClient(entry);
        value = await _probeSize(entry, path);
      }
      return value;
    });
    if (size >= 0) entry.knownSizes[path] = size;
    return size;
  }

  Future<int> _probeSize(_StreamEntry entry, NetworkPath path) async {
    try {
      final client = await _connectedClient(entry);
      return await client.getFileSize(path.value);
    } catch (e) {
      final detail = WebDavClient.lastDiagnostic ?? '$e';
      appendDiagnosticLog('[getFileSize] path=${path.value} err=$detail');
      debugPrint('[NetProxy] getFileSize 失败: $detail');
      return -1;
    }
  }

  Future<Stream<List<int>>?> _openOrNull(
    _StreamEntry entry,
    NetworkPath path,
    int offset,
  ) {
    return _locked(entry, () async {
      final hadClient = entry.client != null;
      var stream = await _openOnce(entry, path, offset);
      if (stream == null && hadClient) {
        // `isConnected()` 只说明「客户端对象还在」，真断线要等第一次 I/O 才暴露
        // （FTP/SMB 都是如此）→ 复用到的死连接自动丢弃重连一次，而不是把失败
        // 直接甩给 mpv（那会表现为「播着播着永远转圈，退出重进才好」，P2-20）。
        await _dropClient(entry);
        stream = await _openOnce(entry, path, offset);
      }
      return stream;
    });
  }

  Future<Stream<List<int>>?> _openOnce(
    _StreamEntry entry,
    NetworkPath path,
    int offset,
  ) async {
    try {
      final client = await _connectedClient(entry);
      return await client.openStream(path.value, offset: offset);
    } catch (e) {
      final detail = WebDavClient.lastDiagnostic ?? '$e';
      lastUpstreamError = detail;
      appendDiagnosticLog(
        '[openStream] path=${path.value} offset=$offset err=$detail',
      );
      debugPrint('[NetProxy] openStream 失败: $detail');
      return null;
    }
  }

  static void appendDiagnosticLog(String line) {
    unawaited(() async {
      try {
        final dir = await getApplicationDocumentsDirectory();
        final file = File('${dir.path}/net_proxy_debug.log');
        final mode = (await file.exists() && await file.length() > 512 * 1024)
            ? FileMode.write
            : FileMode.append;
        await file.writeAsString(
          '${DateTime.now().toIso8601String()} $line\n',
          mode: mode,
        );
      } catch (_) {}
    }());
  }

  /// 丢弃当前远端连接（下次请求会重新建连）。
  Future<void> _dropClient(_StreamEntry entry) async {
    final client = entry.client;
    entry.client = null;
    if (client == null) return;
    try {
      await client.disconnect();
    } catch (_) {
      // 断开失败不影响重连
    }
  }

  Future<T> _locked<T>(_StreamEntry entry, Future<T> Function() action) async {
    final previous = entry.lock;
    final completer = Completer<void>();
    entry.lock = completer.future;
    await previous;
    try {
      return await action();
    } finally {
      completer.complete();
    }
  }

  Future<NetworkClient> _connectedClient(_StreamEntry entry) async {
    final existing = entry.client;
    if (existing != null && existing.isConnected()) return existing;
    final client = clientFactory(entry.connection);
    await client.connect();
    entry.client = client;
    return client;
  }

  String _mimeTypeFor(_StreamEntry entry, NetworkPath path) {
    if (path == entry.primaryPath) return entry.mimeType;
    return networkMimeTypeForFileName(path.relative) ?? 'application/octet-stream';
  }

  ContentType _contentType(String mime) {
    try {
      return ContentType.parse(mime);
    } catch (_) {
      return ContentType.binary;
    }
  }

  Future<void> _closeEntry(_StreamEntry entry) async {
    final client = entry.client;
    entry.client = null;
    if (client != null) {
      try {
        await client.disconnect();
      } catch (_) {
        // 忽略断开异常。
      }
    }
  }

  static Future<void> _text(
    HttpResponse response,
    int status,
    String message,
    bool headOnly, {
    bool overrideStatus = false,
  }) async {
    try {
      if (!overrideStatus) {
        response.statusCode = status;
      }
      final bytes = utf8.encode(message);
      response.headers.contentType = ContentType.text;
      if (!headOnly) {
        response.headers.set('Content-Length', '${bytes.length}');
        response.add(bytes);
      }
      await response.close();
    } catch (_) {
      // 响应可能已被客户端中止（mpv 断开），此时写入会抛 StreamSink is closed，忽略。
    }
  }

  static String sanitizeMimeType(String value) {
    final valid = RegExp(r'^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+*-]+$');
    return valid.hasMatch(value) ? value : 'application/octet-stream';
  }
}

class _StreamEntry {
  final NetworkConnection connection;
  final NetworkPath primaryPath;
  int fileSize;
  final String mimeType;

  final Map<NetworkPath, int> knownSizes = {};
  NetworkClient? client;
  Future<void> lock = Future.value();
  int downloadedBytes = 0;

  /// 滑动窗口：最近约 1 秒内每笔 chunk 的（毫秒时间戳, 字节数），用于计算实时速率。
  final List<_ByteMoment> _moments = [];

  /// 最近 1 秒滑动窗口的真实下载速率（字节/秒）：
  /// 窗口内累计字节 ÷ 实际覆盖时长。下载连续时即「最近 1 秒平均速率」，
  /// 比周期性差分更抗「突发下载 + 采样瞬间错位」带来的抖动。
  double recentSpeedBytesPerSec() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cutoff = now - 1000;
    _moments.removeWhere((m) => m.timeMs < cutoff);
    if (_moments.isEmpty) return 0;
    var bytes = 0;
    var earliest = now;
    for (final m in _moments) {
      bytes += m.bytes;
      if (m.timeMs < earliest) earliest = m.timeMs;
    }
    final spanMs = now - earliest;
    if (spanMs <= 0) return 0;
    return bytes / (spanMs / 1000.0);
  }

  _StreamEntry({
    required this.connection,
    required this.primaryPath,
    required this.fileSize,
    required this.mimeType,
  }) {
    if (fileSize >= 0) knownSizes[primaryPath] = fileSize;
  }
}

/// 一次数据块的传输记录（毫秒时间戳 + 字节数）。
class _ByteMoment {
  final int timeMs;
  final int bytes;
  _ByteMoment(this.timeMs, this.bytes);
}