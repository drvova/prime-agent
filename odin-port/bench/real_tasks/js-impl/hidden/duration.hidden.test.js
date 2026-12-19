'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { parseDuration, formatDuration } = require(process.env.DURATION_MODULE);

test('hidden: parse', () => {
  assert.strictEqual(parseDuration('  2d 3h  '), 183600000);
  assert.strictEqual(parseDuration('1m1ms'), 60001);
  assert.strictEqual(parseDuration('0s'), 0);
  assert.strictEqual(parseDuration('90m'), 5400000);
  for (const bad of ['h', '1 h', 'ms', '1H', null, 12, '1h-5m', '+1s']) {
    assert.throws(() => parseDuration(bad), TypeError, String(bad));
  }
});

test('hidden: format', () => {
  assert.strictEqual(formatDuration(90061001), '1d1h1m1s1ms');
  assert.strictEqual(formatDuration(999), '999ms');
  assert.strictEqual(formatDuration(86400000), '1d');
  assert.strictEqual(formatDuration(3600000 + 1000), '1h1s');
  assert.throws(() => formatDuration(1.5), RangeError);
});

test('hidden: round trip', () => {
  for (const ms of [1, 59999, 3600000, 123456789]) {
    assert.strictEqual(parseDuration(formatDuration(ms)), ms);
  }
});
