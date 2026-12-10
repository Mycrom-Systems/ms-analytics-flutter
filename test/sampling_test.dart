// Tests for the replay sampling hash against the shared test vectors (test/data/hash_vectors.json), which were
// worked out with the service's own rule, so the app and the service agree on which sessions are recorded.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:metricsensei_analytics/src/sampling.dart';

void main() {
  final data = jsonDecode(File('test/data/hash_vectors.json').readAsStringSync()) as Map<String, dynamic>;
  final vectors = (data['vectors'] as List).cast<Map<String, dynamic>>();

  test('bucket matches every shared test vector', () {
    expect(vectors, isNotEmpty);
    for (final v in vectors) {
      expect(bucket(v['text'] as String), v['bucket'], reason: v['text'] as String);
    }
  });

  test('the contract example: bucket("r" + 32 zeros)', () {
    expect(bucket('r${'0' * 32}'), 42);
  });

  test('a session is recorded only when its bucket is below the sample', () {
    final sid = '0' * 32; // bucket 42
    expect(isSampled(sid, 42), isFalse);
    expect(isSampled(sid, 43), isTrue);
    expect(isSampled(sid, 0), isFalse);
    expect(isSampled(sid, 100), isTrue);
  });
}
