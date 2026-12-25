/// RelayDrop HTTP 客户端（protocol.md 全部接口）。
///
/// - 可注入 [http.Client] 以便测试（假 HTTP 层）或定制 TLS/代理；
/// - 错误统一映射：业务错误 → [RelayDropApiException]（带 code），
///   连不上/超时/响应不合协议 → [RelayDropTransportException]；
/// - 本类不做重试：重试策略属于传输引擎（core_transfer），
///   普通查询的重试由调用方按 code 决定；
/// - 不打印任何日志，更不打印 token/密码。
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'errors.dart';
import 'models.dart';

/// 文件下载的流式响应（protocol.md §6.4）。
///
/// 调用方必须消费或取消 [body]，否则连接不释放。
class DownloadResponse {
  const DownloadResponse({
    required this.statusCode,
    required this.body,
    required this.headers,
    this.contentLength,
    this.contentRange,
    this.etag,
  });

  /// 200（全文）或 206（Range 段）。
  final int statusCode;

  /// 原始字节流，流式写盘，禁止整文件读入内存。
  final Stream<List<int>> body;

  /// 响应头（键为小写）。
  final Map<String, String> headers;

  final int? contentLength;

  /// 206 时的 `Content-Range: bytes <start>-<end>/<size>` 解析结果。
  final ContentRange? contentRange;

  /// 整文件哈希（带引号的原始头值，如 `"<sha256>"`）。
  final String? etag;

  bool get isPartial => statusCode == 206;
}

/// `Content-Range` 头的解析结果。
class ContentRange {
  const ContentRange({
    required this.start,
    required this.end,
    required this.totalSize,
  });

  /// 段起始偏移（含）。
  final int start;

  /// 段结束偏移（含）。
  final int end;

  /// 文件总大小；服务端给 `*` 时为 null。
  final int? totalSize;

  int get length => end - start + 1;

  /// 解析 `bytes <start>-<end>/<size|*>`；不合格式返回 null。
  static ContentRange? parse(String? value) {
    if (value == null) return null;
    final match =
        RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(value.trim());
    if (match == null) return null;
    return ContentRange(
      start: int.parse(match.group(1)!),
      end: int.parse(match.group(2)!),
      totalSize: match.group(3) == '*' ? null : int.parse(match.group(3)!),
    );
  }

  @override
  String toString() => 'bytes $start-$end/${totalSize ?? '*'}';
}

class RelayDropClient {
  /// [baseUri] 是服务器根地址（如 `https://nas.example.com:8080` 或带
  /// 路径前缀的反代地址 `https://example.com/relaydrop`）；若已以
  /// `/api/v1` 结尾则原样使用，否则自动补上。
  ///
  /// [deviceToken] 为绑定得到的凭证；绑定前可为 null，绑定成功后用
  /// [setDeviceToken] 注入（或新建客户端）。[httpClient] 注入后
  /// [close] 不会关闭它（所有权归调用方）。
  RelayDropClient({
    required Uri baseUri,
    String? deviceToken,
    http.Client? httpClient,
    this.protocolVersion = '1.1',
    this.requestTimeout = const Duration(seconds: 30),
  })  : _apiBase = _normalizeBase(baseUri),
        _deviceToken = deviceToken,
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null;

  /// 本客户端声明的协议版本（`X-RelayDrop-Protocol` 头，protocol.md §9）。
  final String protocolVersion;

  /// 非流式请求的超时。分块 PUT / 文件下载是流式大传输，不套用此超时
  /// （由引擎的重试与取消控制）。
  final Duration requestTimeout;

  final Uri _apiBase;
  final http.Client _http;
  final bool _ownsHttpClient;
  String? _deviceToken;

  /// 实际使用的 API 基础地址（已含 `/api/v1`）。
  Uri get apiBase => _apiBase;

  /// WebSocket 事件通道地址（`GET /api/v1/ws`，T10）：
  /// http→ws、https→wss，保留反代路径前缀。
  /// 是否可用以 server-info 的 features.websocket 为准。
  Uri get webSocketUri => _apiBase.replace(
        scheme: _apiBase.scheme == 'https' ? 'wss' : 'ws',
        path: '${_apiBase.path}/ws',
      );

  /// 建立 WebSocket 连接所需的请求头（鉴权与 REST 一致，
  /// 走 Authorization 头而非 query，避免 token 进日志）。
  /// 含敏感凭证：不得打印日志。
  Map<String, String> get webSocketHeaders => _headers();

  bool get hasDeviceToken => _deviceToken != null;

  /// 绑定成功后注入凭证。传入 null 表示清除（解绑后）。
  void setDeviceToken(String? token) => _deviceToken = token;

  void close() {
    if (_ownsHttpClient) _http.close();
  }

  static Uri _normalizeBase(Uri base) {
    var path = base.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (!path.endsWith('/api/v1')) path = '$path/api/v1';
    return base.replace(path: path, query: null, fragment: null);
  }

  Uri _uri(String path, [Map<String, String>? query]) {
    final uri = _apiBase.replace(path: '${_apiBase.path}$path');
    return query == null || query.isEmpty
        ? uri
        : uri.replace(queryParameters: query);
  }

  Map<String, String> _headers({bool authenticated = true}) => {
        'Accept': 'application/json',
        'X-RelayDrop-Protocol': protocolVersion,
        if (authenticated && _deviceToken != null)
          'Authorization': 'Bearer $_deviceToken',
      };

  // ---------------------------------------------------------------------
  // 服务器信息与认证
  // ---------------------------------------------------------------------

  /// `GET /server-info`（无需认证，protocol.md §2）。
  Future<ServerInfo> serverInfo() async {
    final json = await _getJson('/server-info', authenticated: false);
    return _decode(() => ServerInfo.fromJson(json));
  }

  /// `POST /auth/bind`（protocol.md §3.1）。
  ///
  /// 密码只在这一次请求中使用，本类不保存它；调用方也不得保存。
  /// 成功后自动把返回的 token 设为本客户端凭证（方便紧接着调接口），
  /// 同时调用方必须把 token 存入平台安全存储。
  Future<BindResult> bind({
    required String username,
    required String password,
    required String deviceName,
    required DevicePlatform platform,
    String? appVersion,
  }) async {
    final json = await _sendJson(
      'POST',
      '/auth/bind',
      authenticated: false,
      body: {
        'username': username,
        'password': password,
        'device': {
          'name': deviceName,
          'platform': platform.wireName,
          if (appVersion != null) 'app_version': appVersion,
        },
      },
    );
    final result = _decode(() => BindResult.fromJson(json));
    _deviceToken = result.deviceToken;
    return result;
  }

  /// `GET /devices`（protocol.md §3.2），含本机，按创建时间升序。
  Future<List<Device>> listDevices() async {
    final json = await _getJson('/devices');
    return _decode(
      () => [
        for (final item in (json['items'] as List<Object?>? ?? const []))
          Device.fromJson((item as Map).cast<String, Object?>()),
      ],
    );
  }

  /// `POST /devices/me/heartbeat`（protocol.md §3.3）。
  Future<HeartbeatResult> heartbeat() async {
    final json = await _sendJson(
      'POST',
      '/devices/me/heartbeat',
      retryable: true,
    );
    return _decode(() => HeartbeatResult.fromJson(json));
  }

  /// `DELETE /devices/me`（protocol.md §3.4）。成功后清除本地凭证。
  Future<void> unbindSelf() async {
    await _sendNoContent('DELETE', '/devices/me');
    _deviceToken = null;
  }

  /// `DELETE /devices/{id}` 远程解绑（protocol.md §3.4）。
  Future<void> unbindDevice(String deviceId) =>
      _sendNoContent('DELETE', '/devices/${Uri.encodeComponent(deviceId)}');

  // ---------------------------------------------------------------------
  // 传输：创建 / 查询 / 状态动作
  // ---------------------------------------------------------------------

  /// `POST /transfers`（protocol.md §5.1）。
  ///
  /// 校验失败（配额、发给自己等）抛 [RelayDropApiException]，
  /// 此时服务端未创建传输、未预留配额。
  Future<Transfer> createTransfer({
    required String recipientDeviceId,
    required List<CreateTransferFile> files,
    String? message,
    int? preferredChunkSize,
    TransferType type = TransferType.files,
    String? idempotencyKey,
  }) async {
    final json = await _sendJson(
      'POST',
      '/transfers',
      // 带幂等键（protocol §5.1）时重试安全：服务端返回已有传输，
      // 不重复预留配额。无键时不重试，避免建出两笔。
      retryable: idempotencyKey != null,
      extraHeaders: {
        if (idempotencyKey != null) 'Idempotency-Key': idempotencyKey,
      },
      body: {
        'recipient_device_id': recipientDeviceId,
        'type': type.wireName,
        if (message != null) 'message': message,
        if (preferredChunkSize != null)
          'preferred_chunk_size': preferredChunkSize,
        'files': [for (final file in files) file.toJson()],
      },
    );
    return _decode(() => Transfer.fromJson(json));
  }

  /// `GET /inbox`（protocol.md §6.2）：ready/accepted，按 ready_at 倒序。
  Future<Page<Transfer>> inbox({int? limit, String? cursor}) async {
    final json = await _getJson('/inbox', query: _pageQuery(limit, cursor));
    return _decode(() => _transferPage(json));
  }

  /// `GET /transfers?role=...`（protocol.md §6.2）。
  Future<Page<Transfer>> listTransfers({
    required TransferRole role,
    TransferStatus? status,
    int? limit,
    String? cursor,
  }) async {
    final json = await _getJson(
      '/transfers',
      query: {
        'role': role.wireName,
        if (status != null) 'status': status.wireName,
        ..._pageQuery(limit, cursor),
      },
    );
    return _decode(() => _transferPage(json));
  }

  /// `GET /transfers/{id}`（protocol.md §6.2）。
  /// 非收发双方（含同账号第三方、跨账号）一律 404 transfer_not_found。
  Future<Transfer> getTransfer(String transferId) async {
    final json = await _getJson(
      '/transfers/${Uri.encodeComponent(transferId)}',
    );
    return _decode(() => Transfer.fromJson(json));
  }

  /// `POST /transfers/{id}/complete`（protocol.md §5.5，幂等）。
  Future<Transfer> completeTransfer(String transferId) =>
      _transferAction(transferId, 'complete');

  /// `POST /transfers/{id}/accept`（仅接收方，幂等）。
  Future<Transfer> acceptTransfer(String transferId) =>
      _transferAction(transferId, 'accept');

  /// `POST /transfers/{id}/reject`（仅接收方、仅 ready，幂等）。
  Future<Transfer> rejectTransfer(String transferId) =>
      _transferAction(transferId, 'reject');

  /// `POST /transfers/{id}/cancel`（仅发送方，uploading/ready，幂等）。
  Future<Transfer> cancelTransfer(String transferId) =>
      _transferAction(transferId, 'cancel');

  /// `POST /transfers/{id}/ack`（仅接收方，校验哈希后调用，幂等）。
  Future<Transfer> ackTransfer(String transferId) =>
      _transferAction(transferId, 'ack');

  Future<Transfer> _transferAction(String transferId, String action) async {
    // 状态动作均幂等（protocol §6.1），传输错误可安全重试一次。
    final json = await _sendJson(
      'POST',
      '/transfers/${Uri.encodeComponent(transferId)}/$action',
      retryable: true,
    );
    return _decode(() => Transfer.fromJson(json));
  }

  // ---------------------------------------------------------------------
  // 分块上传与下载
  // ---------------------------------------------------------------------

  /// `GET /transfers/{tid}/files/{fid}` 已收块位图（protocol.md §5.4）。
  Future<FileChunkState> getFileChunkState(
    String transferId,
    String fileId,
  ) async {
    final json = await _getJson(
      '/transfers/${Uri.encodeComponent(transferId)}'
      '/files/${Uri.encodeComponent(fileId)}',
    );
    return _decode(() => FileChunkState.fromJson(json));
  }

  /// `PUT .../chunks/{index}`（protocol.md §5.3，幂等）。
  ///
  /// [bytes] 是本块的全部字节（长度 = chunk_size，最后一块可短），
  /// [chunkSha256] 是本块字节的 SHA-256 小写十六进制。
  /// 单块在内存中是协议形态（chunk_size 上限 16 MiB），
  /// 引擎控制并发块数即控制内存上界。
  Future<ChunkUploadResult> putChunk({
    required String transferId,
    required String fileId,
    required int index,
    required List<int> bytes,
    required String chunkSha256,
  }) async {
    http.Request buildRequest() => http.Request(
          'PUT',
          _uri(
            '/transfers/${Uri.encodeComponent(transferId)}'
            '/files/${Uri.encodeComponent(fileId)}/chunks/$index',
          ),
        )
          ..headers.addAll({
            ..._headers(),
            'Content-Type': 'application/octet-stream',
            'X-Chunk-Sha256': chunkSha256,
          })
          ..bodyBytes = bytes;
    // 分块 PUT 幂等（protocol §5.3），引擎会退避重试；这里给
    // 单次尝试设上限，避免连接黑洞时无限挂住（取消也打不断）。
    // 16 MiB 上限块在慢上行下也够用。
    final json = await _withTransportRetry(() async {
      final response = await _sendStreamed(
        buildRequest(),
        timeout: const Duration(minutes: 3),
      );
      return _readJson(response);
    });
    return _decode(() => ChunkUploadResult.fromJson(json));
  }

  /// `GET .../files/{fid}/content`（protocol.md §6.4）。
  ///
  /// [rangeStart] 非 null 时带 `Range: bytes=<start>-<rangeEnd?>`；
  /// [ifRangeEtag] 非 null 时带 `If-Range`（文件已变则服务端回 200 全文）。
  /// 状态非 200/206 时读完错误体并抛 [RelayDropApiException]
  /// （如 416 range_not_satisfiable、409 未 accept）。
  Future<DownloadResponse> downloadFile({
    required String transferId,
    required String fileId,
    int? rangeStart,
    int? rangeEnd,
    String? ifRangeEtag,
  }) async {
    final request = http.Request(
      'GET',
      _uri(
        '/transfers/${Uri.encodeComponent(transferId)}'
        '/files/${Uri.encodeComponent(fileId)}/content',
      ),
    )..headers.addAll({
        ..._headers(),
        'Accept': 'application/octet-stream',
        if (rangeStart != null) 'Range': 'bytes=$rangeStart-${rangeEnd ?? ''}',
        if (ifRangeEtag != null) 'If-Range': ifRangeEtag,
      });
    final response = await _sendStreamed(request);
    if (response.statusCode != 200 && response.statusCode != 206) {
      // 错误响应体是 JSON，读完再抛，连接才能复用/释放。
      await _readJson(response); // 必然抛错
      throw StateError('unreachable');
    }
    return DownloadResponse(
      statusCode: response.statusCode,
      // 流中途断开统一归传输层错误，下载引擎才能断点重试
      // （底层可能是 SocketException 等非 ClientException）。
      body: response.stream.handleError((Object e) {
        if (e is RelayDropTransportException) throw e;
        throw RelayDropTransportException('download stream failed', cause: e);
      }),
      headers: response.headers,
      contentLength: response.contentLength,
      contentRange: ContentRange.parse(response.headers['content-range']),
      etag: response.headers['etag'],
    );
  }

  // ---------------------------------------------------------------------
  // 内部：请求发送与错误映射
  // ---------------------------------------------------------------------

  Map<String, String> _pageQuery(int? limit, String? cursor) => {
        if (limit != null) 'limit': '$limit',
        if (cursor != null) 'cursor': cursor,
      };

  Page<Transfer> _transferPage(Map<String, Object?> json) => Page(
        items: [
          for (final item in (json['items'] as List<Object?>? ?? const []))
            Transfer.fromJson((item as Map).cast<String, Object?>()),
        ],
        nextCursor: json['next_cursor'] as String?,
      );

  Future<Map<String, Object?>> _getJson(
    String path, {
    bool authenticated = true,
    Map<String, String>? query,
  }) {
    // GET 幂等：传输错误（多为复用到失效的 keep-alive 连接）
    // 自动换新连接重试一次。
    return _withTransportRetry(() async {
      final request = http.Request('GET', _uri(path, query))
        ..headers.addAll(_headers(authenticated: authenticated));
      final response = await _sendStreamed(request, timeout: requestTimeout);
      return _readJson(response);
    });
  }

  Future<Map<String, Object?>> _sendJson(
    String method,
    String path, {
    bool authenticated = true,
    Map<String, Object?>? body,
    Map<String, String>? extraHeaders,
    bool retryable = false,
  }) {
    Future<Map<String, Object?>> attempt() async {
      final request = http.Request(method, _uri(path))
        ..headers.addAll({
          ..._headers(authenticated: authenticated),
          ...?extraHeaders,
          if (body != null) 'Content-Type': 'application/json; charset=utf-8',
        });
      if (body != null) request.body = jsonEncode(body);
      final response = await _sendStreamed(request, timeout: requestTimeout);
      return _readJson(response);
    }

    return retryable ? _withTransportRetry(attempt) : attempt();
  }

  /// 幂等请求在传输层失败时重试（新连接）：共 3 次尝试，
  /// 间隔 300ms / 900ms。真机经 FlClash Tailscale 出站时
  /// 新连接拨号偶发连续失败数秒，立即重试一次常一起失败；
  /// 拉开间隔才能等拨号窗口恢复。业务错误（ApiException）
  /// 不重试——服务端已明确拒绝。
  Future<T> _withTransportRetry<T>(Future<T> Function() attempt) async {
    const delays = [Duration(milliseconds: 300), Duration(milliseconds: 900)];
    for (var i = 0;; i++) {
      try {
        return await attempt();
      } on RelayDropTransportException {
        if (i >= delays.length) rethrow;
        await Future<void>.delayed(delays[i]);
      }
    }
  }

  Future<void> _sendNoContent(String method, String path) async {
    final request = http.Request(method, _uri(path))
      ..headers.addAll(_headers());
    final response = await _sendStreamed(request, timeout: requestTimeout);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      await response.stream.drain<void>();
      return;
    }
    await _readJson(response); // 必然抛错
  }

  Future<http.StreamedResponse> _sendStreamed(
    http.BaseRequest request, {
    Duration? timeout,
  }) async {
    try {
      final future = _http.send(request);
      return timeout == null ? await future : await future.timeout(timeout);
    } on TimeoutException catch (e) {
      throw RelayDropTransportException('request timed out', cause: e);
    } on http.ClientException catch (e) {
      throw RelayDropTransportException('network error', cause: e);
    } on Exception catch (e) {
      throw RelayDropTransportException('network error', cause: e);
    }
  }

  /// 读完响应体：2xx 返回 JSON 对象；非 2xx 按 §1.3 映射为
  /// [RelayDropApiException]（错误体不合格式时降级为 unknown code，
  /// 保留 HTTP 状态码，绝不把原始响应体塞进异常消息）。
  Future<Map<String, Object?>> _readJson(http.StreamedResponse response) async {
    final String text;
    try {
      text = await response.stream.bytesToString();
    } on RelayDropApiException {
      rethrow;
    } on Exception catch (e) {
      // 流中途断开的错误类型不止 ClientException（还有
      // SocketException / HttpException / 非法 UTF-8 的
      // FormatException），统一归传输层，调用方才能重试。
      throw RelayDropTransportException('failed reading response', cause: e);
    }
    final isSuccess = response.statusCode >= 200 && response.statusCode < 300;
    Object? decoded;
    if (text.isNotEmpty) {
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        if (isSuccess) {
          throw const RelayDropTransportException('response is not valid JSON');
        }
      }
    }
    if (isSuccess) {
      if (decoded is Map) return decoded.cast<String, Object?>();
      throw const RelayDropTransportException(
        'expected a JSON object response',
      );
    }
    String rawCode = '';
    String message = 'request failed with status ${response.statusCode}';
    Map<String, Object?>? details;
    if (decoded is Map) {
      final error = decoded['error'];
      if (error is Map) {
        rawCode = error['code'] as String? ?? '';
        message = error['message'] as String? ?? message;
        final rawDetails = error['details'];
        if (rawDetails is Map) details = rawDetails.cast<String, Object?>();
      }
    }
    throw RelayDropApiException(
      statusCode: response.statusCode,
      code: RelayDropErrorCode.fromWire(rawCode),
      rawCode: rawCode,
      message: message,
      details: details,
      retryAfter: _parseRetryAfter(response.headers['retry-after']),
    );
  }

  Duration? _parseRetryAfter(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    if (seconds != null) return Duration(seconds: seconds);
    // HTTP-date（IMF-fixdate）形式，如 "Wed, 21 Oct 2015 07:28:00 GMT"。
    // 协议约定用秒数，这里只是兼容其他实现；不用 dart:io 的 HttpDate
    // 是为了保持核心层平台无关。
    final match = RegExp(
      r'^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
    ).firstMatch(value.trim());
    if (match == null) return null;
    const months = {
      'Jan': 1,
      'Feb': 2,
      'Mar': 3,
      'Apr': 4,
      'May': 5,
      'Jun': 6,
      'Jul': 7,
      'Aug': 8,
      'Sep': 9,
      'Oct': 10,
      'Nov': 11,
      'Dec': 12,
    };
    final month = months[match.group(2)];
    if (month == null) return null;
    final date = DateTime.utc(
      int.parse(match.group(3)!),
      month,
      int.parse(match.group(1)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
      int.parse(match.group(6)!),
    );
    final diff = date.difference(DateTime.now().toUtc());
    return diff.isNegative ? Duration.zero : diff;
  }

  T _decode<T>(T Function() parse) {
    try {
      return parse();
    } on FormatException catch (e) {
      throw RelayDropTransportException(
        'response does not match protocol',
        cause: e,
      );
    } on TypeError catch (e) {
      throw RelayDropTransportException(
        'response does not match protocol',
        cause: e,
      );
    }
  }
}
