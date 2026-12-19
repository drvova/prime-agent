'use strict';

// Units, largest first: d (day), h (hour), m (minute), s (second), ms (millisecond).
const UNITS = { d: 86400000, h: 3600000, m: 60000, s: 1000, ms: 1 };

/**
 * parseDuration(text) -> number of milliseconds.
 *
 * `text` is one or more components "<non-negative integer><unit>", unit one of
 * d, h, m, s, ms (lower case), optionally separated by whitespace; surrounding
 * whitespace is ignored. Examples: "45s" -> 45000, "1h30m" -> 5400000,
 * "1h 5m 3s" -> 3903000, "500ms" -> 500.
 * Anything else (empty string, unknown unit, decimals, signs, a bare number,
 * a non-string) throws a TypeError.
 */
function parseDuration(text) {
  throw new Error('not implemented');
}

/**
 * formatDuration(ms) -> string, the inverse of parseDuration: the units d, h, m,
 * s, ms from largest to smallest, zero units omitted, no separators.
 * Examples: 5400000 -> "1h30m", 90061001 -> "1d1h1m1s1ms", 1500 -> "1s500ms".
 * 0 -> "0s". A negative or non-integer number throws a RangeError.
 */
function formatDuration(ms) {
  throw new Error('not implemented');
}

module.exports = { parseDuration, formatDuration, UNITS };
