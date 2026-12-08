/// 纯 Dart MKV/Matroska 内嵌封面提取器（走 HTTP Range / 流式按需读取，不下整片）。
///
/// 工作流程：
/// 1. 读文件开头 64 KB，定位 `Segment (0x18538067)` 数据起点及 `SeekHead (0x114D9B74)`；
/// 2. 在 `SeekHead` 里查 `SeekID == 0x1941A469 (Attachments)` 的偏移量；
/// 3. 若命中，只从 `segmentDataStart + seekPosition` 处再读一次（上限 3 MB），
///    解析 `AttachedFile (0x61A7)` 中的 `FileName` / `FileMimeType` / `FileData`；
/// 4. 挑选最合适的图片附件（优先文件名含 cover/poster/folder，否则取任意 image/*）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:moumou/services/network/network_client.dart';

class MkvCoverExtractor {
  MkvCoverExtractor._();

  static const int _idEbml = 0x1A45DFA3;
  static const int _idSegment = 0x18538067;
  static const int _idSeekHead = 0x114D9B74;
  static const int _idSeek = 0x4DBB;
  static const int _idSeekId = 0x53AB;
  static const int _idSeekPosition = 0x53AC;
  static const int _idAttachments = 0x1941A469;
  static const int _idAttachedFile = 0x61A7;
  static const int _idFileName = 0x466E;
  static const int _idFileMimeType = 0x4660;
  static const int _idFileData = 0x465C;

  static const int _headerReadBytes = 64 * 1024;
  static const int _attachmentsMaxBytes = 3 * 1024 * 1024;

  /// 从远程 MKV 提取内嵌封面字节；无内嵌封面或解析失败返回 null。
  static Future<Uint8List?> extract(
    NetworkClient client,
    String remotePath,
  ) async {
    try {
      final head = await _readSlice(client, remotePath, 0, _headerReadBytes);
      if (head == null || head.length < 16) return null;

      // 确认 EBML 头
      final first = _readElementHeader(head, 0);
      if (first == null || first.id != _idEbml) return null;
      var pos = first.dataStart + (first.size ?? 0);
      if (pos >= head.length) return null;

      // 定位 Segment
      final seg = _readElementHeader(head, pos);
      if (seg == null || seg.id != _idSegment) return null;
      final segmentDataStart = seg.dataStart;

      // 在已读的开头区块里扫顶层元素：直接找 Attachments 或从 SeekHead 找它的偏移
      int? attachmentsRelPos;
      var cursor = segmentDataStart;
      while (cursor < head.length) {
        final el = _readElementHeader(head, cursor);
        if (el == null) break;
        final end = el.size != null ? el.dataStart + el.size! : head.length;

        if (el.id == _idAttachments) {
          // Attachments 就在文件头附近，直接读并解析
          final bytes = end <= head.length
              ? head.sublist(el.dataStart, end)
              : await _readSlice(
                  client,
                  remotePath,
                  el.dataStart,
                  (el.size ?? _attachmentsMaxBytes).clamp(
                    0,
                    _attachmentsMaxBytes,
                  ),
                );
          if (bytes != null) {
            return _pickCoverFromAttachments(bytes);
          }
          return null;
        }

        if (el.id == _idSeekHead && end <= head.length) {
          final found = _findAttachmentsInSeekHead(
            head,
            el.dataStart,
            end,
          );
          if (found != null) {
            attachmentsRelPos = found;
            break;
          }
        }

        if (el.size == null || end <= cursor) break;
        cursor = end;
      }

      if (attachmentsRelPos == null || attachmentsRelPos < 0) return null;

      // 跳到 Attachments 绝对偏移处读附件区（只读上限 3 MB）
      final absOffset = segmentDataStart + attachmentsRelPos;
      final chunk = await _readSlice(
        client,
        remotePath,
        absOffset,
        _attachmentsMaxBytes,
      );
      if (chunk == null || chunk.length < 8) return null;

      final attHeader = _readElementHeader(chunk, 0);
      if (attHeader == null || attHeader.id != _idAttachments) return null;
      final attEnd = attHeader.size != null
          ? (attHeader.dataStart + attHeader.size!).clamp(0, chunk.length)
          : chunk.length;
      if (attEnd <= attHeader.dataStart) return null;

      return _pickCoverFromAttachments(
        chunk.sublist(attHeader.dataStart, attEnd),
      );
    } catch (_) {
      return null;
    }
  }

  /// 从 [offset] 读取最多 [maxBytes] 字节后立即取消流，避免拉取整片。
  static Future<Uint8List?> _readSlice(
    NetworkClient client,
    String remotePath,
    int offset,
    int maxBytes,
  ) async {
    if (maxBytes <= 0) return null;
    final stream = await client.openStream(remotePath, offset: offset);
    final builder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List?>();
    late StreamSubscription<List<int>> sub;
    sub = stream.listen(
      (chunk) {
        if (completer.isCompleted) return;
        final remaining = maxBytes - builder.length;
        if (remaining <= 0) {
          completer.complete(builder.takeBytes());
          unawaited(sub.cancel());
          return;
        }
        if (chunk.length >= remaining) {
          builder.add(chunk.sublist(0, remaining));
          completer.complete(builder.takeBytes());
          unawaited(sub.cancel());
        } else {
          builder.add(chunk);
        }
      },
      onError: (_) {
        if (!completer.isCompleted) {
          final got = builder.takeBytes();
          completer.complete(got.isEmpty ? null : got);
        }
      },
      onDone: () {
        if (!completer.isCompleted) {
          final got = builder.takeBytes();
          completer.complete(got.isEmpty ? null : got);
        }
      },
      cancelOnError: true,
    );
    return completer.future.timeout(
      const Duration(seconds: 12),
      onTimeout: () {
        unawaited(sub.cancel());
        final got = builder.takeBytes();
        return got.isEmpty ? null : got;
      },
    );
  }

  static int? _findAttachmentsInSeekHead(Uint8List buf, int start, int end) {
    var pos = start;
    while (pos < end) {
      final el = _readElementHeader(buf, pos);
      if (el == null || el.size == null) break;
      final elEnd = (el.dataStart + el.size!).clamp(0, end);
      if (el.id == _idSeek) {
        int? seekId;
        int? seekPos;
        var inner = el.dataStart;
        while (inner < elEnd) {
          final sub = _readElementHeader(buf, inner);
          if (sub == null || sub.size == null) break;
          final subEnd = (sub.dataStart + sub.size!).clamp(0, elEnd);
          if (sub.id == _idSeekId) {
            seekId = _readBigEndianUint(buf, sub.dataStart, subEnd);
          } else if (sub.id == _idSeekPosition) {
            seekPos = _readBigEndianUint(buf, sub.dataStart, subEnd);
          }
          if (subEnd <= inner) break;
          inner = subEnd;
        }
        if (seekId == _idAttachments && seekPos != null) {
          return seekPos;
        }
      }
      if (elEnd <= pos) break;
      pos = elEnd;
    }
    return null;
  }

  static Uint8List? _pickCoverFromAttachments(Uint8List data) {
    Uint8List? preferred;
    Uint8List? fallback;
    var pos = 0;
    while (pos < data.length) {
      final el = _readElementHeader(data, pos);
      if (el == null || el.size == null) break;
      final elEnd = (el.dataStart + el.size!).clamp(0, data.length);
      if (el.id == _idAttachedFile) {
        String name = '';
        String mime = '';
        Uint8List? fileBytes;
        var inner = el.dataStart;
        while (inner < elEnd) {
          final sub = _readElementHeader(data, inner);
          if (sub == null || sub.size == null) break;
          final subEnd = (sub.dataStart + sub.size!).clamp(0, elEnd);
          if (sub.id == _idFileName) {
            name = utf8.decode(
              data.sublist(sub.dataStart, subEnd),
              allowMalformed: true,
            );
          } else if (sub.id == _idFileMimeType) {
            mime = utf8.decode(
              data.sublist(sub.dataStart, subEnd),
              allowMalformed: true,
            );
          } else if (sub.id == _idFileData && subEnd > sub.dataStart) {
            fileBytes = data.sublist(sub.dataStart, subEnd);
          }
          if (subEnd <= inner) break;
          inner = subEnd;
        }
        if (fileBytes != null && fileBytes.length > 64) {
          final lowerName = name.toLowerCase();
          final lowerMime = mime.toLowerCase();
          final isImage = lowerMime.startsWith('image/') ||
              lowerName.endsWith('.jpg') ||
              lowerName.endsWith('.jpeg') ||
              lowerName.endsWith('.png') ||
              lowerName.endsWith('.webp');
          if (isImage) {
            final isCoverName = lowerName.contains('cover') ||
                lowerName.contains('poster') ||
                lowerName.contains('folder');
            if (isCoverName) {
              preferred = fileBytes;
              break;
            }
            fallback ??= fileBytes;
          }
        }
      }
      if (elEnd <= pos) break;
      pos = elEnd;
    }
    return preferred ?? fallback;
  }

  static _EbmlHeader? _readElementHeader(Uint8List buf, int offset) {
    if (offset >= buf.length) return null;
    final idRes = _readVint(buf, offset, keepMarker: true);
    if (idRes == null) return null;
    final sizeRes = _readVint(buf, idRes.nextOffset, keepMarker: false);
    if (sizeRes == null) return null;
    final isUnknownSize = sizeRes.isAllOnes;
    return _EbmlHeader(
      id: idRes.value,
      size: isUnknownSize ? null : sizeRes.value,
      dataStart: sizeRes.nextOffset,
    );
  }

  static _VintResult? _readVint(
    Uint8List buf,
    int offset, {
    required bool keepMarker,
  }) {
    if (offset >= buf.length) return null;
    final first = buf[offset];
    if (first == 0) return null;
    var length = 1;
    var mask = 0x80;
    while (length <= 8 && (first & mask) == 0) {
      mask >>= 1;
      length++;
    }
    if (length > 8 || offset + length > buf.length) return null;
    var value = keepMarker ? first : (first & (mask - 1));
    var allOnes = (first & (mask - 1)) == (mask - 1);
    for (var i = 1; i < length; i++) {
      final b = buf[offset + i];
      value = (value << 8) | b;
      if (b != 0xFF) allOnes = false;
    }
    return _VintResult(
      value: value,
      nextOffset: offset + length,
      isAllOnes: allOnes,
    );
  }

  static int _readBigEndianUint(Uint8List buf, int start, int end) {
    var v = 0;
    for (var i = start; i < end; i++) {
      v = (v << 8) | buf[i];
    }
    return v;
  }
}

class _EbmlHeader {
  final int id;
  final int? size;
  final int dataStart;

  const _EbmlHeader({
    required this.id,
    required this.size,
    required this.dataStart,
  });
}

class _VintResult {
  final int value;
  final int nextOffset;
  final bool isAllOnes;

  const _VintResult({
    required this.value,
    required this.nextOffset,
    required this.isAllOnes,
  });
}
