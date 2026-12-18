'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { parseDuration, formatDuration } = require('../src/duration');

test('parses single units', () => {
  assert.strictEqual(parseDuration('45s'), 45000);
  assert.strictEqual(parseDuration('2d'), 172800000);
  assert.strictEqual(parseDuration('500ms'), 500);
});

test('parses compound durations', () => {
  assert.strictEqual(parseDuration('1h30m'), 5400000);
  assert.strictEqual(parseDuration('1h 5m 3s'), 3903000);
});

test('rejects invalid input', () => {
  for (const bad of ['', 'abc', '5x', '1.5h', '10', '-3s']) {
    assert.throws(() => parseDuration(bad), TypeError, bad);
  }
});

test('formats durations', () => {
  assert.strictEqual(formatDuration(5400000), '1h30m');
  assert.strictEqual(formatDuration(0), '0s');
  assert.strictEqual(formatDuration(1500), '1s500ms');
});

test('rejects negative durations', () => {
  assert.throws(() => formatDuration(-1), RangeError);
});
