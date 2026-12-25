/// RelayDrop 专用 HTTP 客户端工厂（主 isolate 与传输 isolate 共用）。
///
/// 真机问题（2026-12-25）：FlClash 开系统代理时 PC 上有
/// http_proxy 环境变量，Dart HttpClient 默认 findProxyFromEnvironment
/// 的 no_proxy 只支持后缀匹配、不支持 100.64.0.0/10 这类 CIDR，
/// 于是访问 Tailscale 地址的请求被塞进代理端口而失败/超时，
/// 而 Go CLI/curl 因支持 CIDR 豁免能通。修复：私网/Tailscale/
/// 本机地址一律 DIRECT（隧道在系统层，应用层不该再套代理），
/// 公网域名仍走环境代理（反代部署场景不受影响）。
///
/// 另外缩短 idleTimeout：经 FlClash Tailscale 出站复用的
/// keep-alive 连接容易在路径切换（DERP↔直连）后失效，
/// 闲置几秒就关掉，下个请求走新连接；配合协议层对幂等
/// 请求的传输错误自动重试一次，间歇性失败可自愈。
library;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// host 是否为本机/私网/Tailscale 地址（应直连、不走环境代理）。
bool isDirectHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h.endsWith('.local') || h.endsWith('.ts.net')) {
    return true;
  }
  final addr = InternetAddress.tryParse(h);
  if (addr == null) return false;
  if (addr.isLoopback || addr.isLinkLocal) return true;
  final bytes = addr.rawAddress;
  if (addr.type == InternetAddressType.IPv4) {
    final a = bytes[0], b = bytes[1];
    return a == 10 || // 10/8
        (a == 172 && b >= 16 && b <= 31) || // 172.16/12
        (a == 192 && b == 168) || // 192.168/16
        (a == 100 && b >= 64 && b <= 127) || // 100.64/10 Tailscale CGNAT
        (a == 169 && b == 254); // 169.254/16
  }
  // IPv6：唯一本地 fc00::/7、链路本地 fe80::/10（isLinkLocal 已覆盖后者）。
  return (bytes[0] & 0xfe) == 0xfc;
}

/// 代理决策：私网直连，其余按环境变量（与 dart:io 默认一致）。
String relayDropFindProxy(Uri uri) {
  if (isDirectHost(uri.host)) return 'DIRECT';
  return HttpClient.findProxyFromEnvironment(uri);
}

/// 新建一个配置好的 HTTP 客户端。调用方负责 close。
http.Client createRelayDropHttpClient() {
  final inner = HttpClient()
    ..findProxy = relayDropFindProxy
    ..connectionTimeout = const Duration(seconds: 10)
    // 闲置连接尽快关闭，避免复用到路径切换后失效的连接。
    ..idleTimeout = const Duration(seconds: 3);
  return IOClient(inner);
}
