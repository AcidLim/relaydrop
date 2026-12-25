import 'package:core_domain/core_domain.dart';
import 'package:test/test.dart';

class FakeDeviceRepository implements DeviceRepository {
  List<Device> devices = const [];
  BoundDevice? bound;
  String? unboundId;

  @override
  Future<ServerInfo> serverInfo() => throw UnimplementedError();

  @override
  Future<BoundDevice> bind({
    required String username,
    required String password,
    required String deviceName,
    required DevicePlatform platform,
    String? appVersion,
  }) async => bound!;

  @override
  Future<List<Device>> listDevices() async => devices;

  @override
  Future<Heartbeat> heartbeat() async =>
      Heartbeat(serverTime: DateTime.utc(2026, 12, 25), inboxPendingCount: 3);

  @override
  Future<void> unbindSelf() async {}

  @override
  Future<void> unbindDevice(String deviceId) async {
    unboundId = deviceId;
  }
}

class FakeTransferRepository implements TransferRepository {
  final List<String> calls = [];

  Transfer _transfer(String id, TransferStatus status) => Transfer(
    id: id,
    type: TransferType.files,
    status: status,
    senderDeviceId: 'sender',
    senderNameSnapshot: 'phone',
    recipientDeviceId: 'me',
    totalSize: 10,
    chunkSize: 4,
    files: const [],
  );

  @override
  Future<TransferPage> inbox({int? limit, String? cursor}) async =>
      TransferPage(items: [_transfer('t1', TransferStatus.ready)]);

  @override
  Future<TransferPage> sentTransfers({
    TransferStatus? status,
    int? limit,
    String? cursor,
  }) async => const TransferPage(items: []);

  @override
  Future<TransferPage> receivedTransfers({
    TransferStatus? status,
    int? limit,
    String? cursor,
  }) async => const TransferPage(items: []);

  @override
  Future<Transfer> getTransfer(String transferId) async =>
      _transfer(transferId, TransferStatus.ready);

  @override
  Future<Transfer> accept(String transferId) async {
    calls.add('accept:$transferId');
    return _transfer(transferId, TransferStatus.accepted);
  }

  @override
  Future<Transfer> reject(String transferId) async {
    calls.add('reject:$transferId');
    return _transfer(transferId, TransferStatus.rejected);
  }

  @override
  Future<Transfer> cancel(String transferId) async {
    calls.add('cancel:$transferId');
    return _transfer(transferId, TransferStatus.cancelled);
  }

  @override
  Future<Transfer> acknowledge(String transferId) async {
    calls.add('ack:$transferId');
    return _transfer(transferId, TransferStatus.completed);
  }
}

Device device(String id, {bool isSelf = false}) => Device(
  id: id,
  name: id,
  platform: DevicePlatform.linux,
  online: true,
  isSelf: isSelf,
);

void main() {
  group('文件名清洗（protocol.md §1.4）', () {
    test('去掉路径前缀防穿越', () {
      expect(sanitizeDisplayFileName('../../etc/passwd'), 'passwd');
      expect(sanitizeDisplayFileName(r'C:\Users\lin\photo.jpg'), 'photo.jpg');
      expect(sanitizeDisplayFileName('/tmp/a/b.txt'), 'b.txt');
    });

    test('去除控制字符与首尾空白点号', () {
      expect(sanitizeDisplayFileName('  .hidden.txt. '), 'hidden.txt');
      expect(sanitizeDisplayFileName('a\u0000b\u001fc.txt'), 'abc.txt');
    });

    test('清洗后为空返回 null', () {
      expect(sanitizeDisplayFileName(''), isNull);
      expect(sanitizeDisplayFileName('...'), isNull);
      expect(sanitizeDisplayFileName('/'), isNull);
      expect(sanitizeDisplayFileName('   '), isNull);
    });

    test('超过 255 字节返回 null（按 UTF-8 字节计）', () {
      expect(sanitizeDisplayFileName('a' * 255), 'a' * 255);
      expect(sanitizeDisplayFileName('a' * 256), isNull);
      // 中文每字 3 字节：85 字 = 255 字节可用，86 字超限。
      expect(sanitizeDisplayFileName('文' * 85), isNotNull);
      expect(sanitizeDisplayFileName('文' * 86), isNull);
    });

    test('同名文件允许，清洗结果相同', () {
      expect(
        sanitizeDisplayFileName('a/photo.jpg'),
        sanitizeDisplayFileName('b/photo.jpg'),
      );
    });
  });

  group('校验工具', () {
    test('sha256 格式', () {
      expect(isValidSha256Hex(emptySha256), isTrue);
      expect(isValidSha256Hex(emptySha256.toUpperCase()), isFalse);
      expect(isValidSha256Hex('abc'), isFalse);
    });

    test('chunkCountFor', () {
      expect(chunkCountFor(size: 0, chunkSize: 4), 0);
      expect(chunkCountFor(size: 1, chunkSize: 4), 1);
      expect(chunkCountFor(size: 8, chunkSize: 4), 2);
      expect(chunkCountFor(size: 9, chunkSize: 4), 3);
      expect(() => chunkCountFor(size: 1, chunkSize: 0), throwsArgumentError);
    });

    test('设备名与附言长度', () {
      expect(isValidDeviceName(''), isFalse);
      expect(isValidDeviceName('  '), isFalse);
      expect(isValidDeviceName('天选6 Pro'), isTrue);
      expect(isValidDeviceName('x' * 65), isFalse);
      expect(isValidTransferMessage(null), isTrue);
      expect(isValidTransferMessage('x' * 2001), isFalse);
    });
  });

  group('实体规则', () {
    test('状态机可操作性', () {
      expect(TransferStatus.ready.canAccept, isTrue);
      expect(TransferStatus.ready.canReject, isTrue);
      expect(TransferStatus.ready.canDownload, isFalse);
      expect(TransferStatus.accepted.canDownload, isTrue);
      expect(TransferStatus.accepted.canCancel, isFalse);
      expect(TransferStatus.uploading.canCancel, isTrue);
      expect(TransferStatus.completed.isTerminal, isTrue);
    });

    test('过期展示判定以 expires_at 为准', () {
      final transfer = Transfer(
        id: 't',
        type: TransferType.files,
        status: TransferStatus.ready,
        senderDeviceId: 'a',
        senderNameSnapshot: 'a',
        recipientDeviceId: 'b',
        totalSize: 0,
        chunkSize: 4,
        expiresAt: DateTime.utc(2027, 1, 1),
        files: const [],
      );
      expect(transfer.isExpiredAt(DateTime.utc(2026, 12, 31)), isFalse);
      expect(transfer.isExpiredAt(DateTime.utc(2027, 1, 1)), isTrue);
    });
  });

  group('FileSource', () {
    test('MemoryFileSource 可重复打开且分片产出', () async {
      final source = MemoryFileSource(
        name: 'a.bin',
        bytes: [1, 2, 3, 4, 5],
        chunkLength: 2,
      );
      expect(source.size, 5);
      expect(await source.openRead().expand((e) => e).toList(), [
        1,
        2,
        3,
        4,
        5,
      ]);
      expect(await source.openRead().expand((e) => e).toList(), [
        1,
        2,
        3,
        4,
        5,
      ]);
    });
  });

  group('用例', () {
    test('BindDevice 预检拒绝空用户名/超长设备名，不发请求', () {
      final repo = FakeDeviceRepository();
      final bind = BindDevice(repo);
      expect(
        () => bind(
          username: ' ',
          password: 'x',
          deviceName: 'd',
          platform: DevicePlatform.linux,
        ),
        throwsA(isA<DomainValidationException>()),
      );
      expect(
        () => bind(
          username: 'lin',
          password: 'x',
          deviceName: 'x' * 65,
          platform: DevicePlatform.linux,
        ),
        throwsA(isA<DomainValidationException>()),
      );
    });

    test('ListSendTargets 排除本机', () async {
      final repo = FakeDeviceRepository()
        ..devices = [device('me', isSelf: true), device('phone')];
      final targets = await ListSendTargets(repo)();
      expect(targets.map((d) => d.id), ['phone']);
    });

    test('接受/拒收/取消/确认委托仓储，空 ID 预检失败', () async {
      final repo = FakeTransferRepository();
      await AcceptTransfer(repo)('t1');
      await RejectTransfer(repo)('t2');
      await CancelTransfer(repo)('t3');
      await AcknowledgeTransfer(repo)('t4');
      expect(repo.calls, ['accept:t1', 'reject:t2', 'cancel:t3', 'ack:t4']);
      expect(
        () => AcceptTransfer(repo)(''),
        throwsA(isA<DomainValidationException>()),
      );
    });
  });
}
