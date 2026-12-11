import 'dart:async';

import 'package:feiniu_music/app/services/inflight.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('InFlight 并发合并', () {
    test('同一 key 并发只执行一次，且两个调用方拿到同一个结果', () async {
      final inflight = InFlight<int>();
      var calls = 0;

      Future<int> body() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return 42;
      }

      final a = inflight.run('k', body);
      final b = inflight.run('k', body);

      // 关键：必须能完成。8.8.35 的写法在这里会永久挂起。
      final results = await Future.wait([a, b]).timeout(
        const Duration(seconds: 2),
        onTimeout: () => throw StateError('合并逻辑死锁：Future 永不完成'),
      );

      expect(calls, 1, reason: '两个调用应共用一次请求');
      expect(results, [42, 42]);
      expect(inflight.pendingCount, 0, reason: '完成后必须释放');
    });

    test('完成后同一个 key 可以再次执行', () async {
      final inflight = InFlight<int>();
      var calls = 0;
      Future<int> body() async {
        calls++;
        return calls;
      }

      expect(await inflight.run('k', body), 1);
      expect(await inflight.run('k', body), 2);
      expect(calls, 2);
    });

    test('失败会传播给所有调用方，并且之后可以重试', () async {
      final inflight = InFlight<int>();
      var calls = 0;
      Future<int> failing() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        throw StateError('boom');
      }

      final a = inflight.run('k', failing);
      final b = inflight.run('k', failing);

      await expectLater(a, throwsA(isA<StateError>()));
      await expectLater(b, throwsA(isA<StateError>()));
      expect(calls, 1);
      expect(inflight.pendingCount, 0, reason: '失败也要释放，不能被钉死');

      // 再调一次应该重新执行（calls 变 2）
      await expectLater(inflight.run('k', failing), throwsA(isA<StateError>()));
      expect(calls, 2);
    });

    test('不同 key 互不影响', () async {
      final inflight = InFlight<int>();
      var calls = 0;
      Future<int> body() async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return calls;
      }

      final results = await Future.wait([
        inflight.run('a', body),
        inflight.run('b', body),
      ]);
      expect(calls, 2);
      expect(results.length, 2);
    });
  });
}
