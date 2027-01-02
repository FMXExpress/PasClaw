'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { wrap } = require('./wrap.js');

test('long word is split', () => {
  assert.strictEqual(wrap('abcdefghij', 4), 'abcd\nefgh\nij');
});

test('long word among others', () => {
  assert.strictEqual(wrap('a abcdefgh b', 4), 'a\nabcd\nefgh\nb');
});

test('existing newlines and empty lines kept', () => {
  assert.strictEqual(wrap('a b\n\nc d', 3), 'a b\n\nc d');
});

test('space runs collapse', () => {
  assert.strictEqual(wrap('a    b', 10), 'a b');
});

test('no leading or trailing spaces', () => {
  for (const line of wrap('  lead and trail  words here  ', 6).split('\n')) {
    assert.strictEqual(line, line.trim());
  }
});

test('exact fit', () => {
  assert.strictEqual(wrap('abc def', 3), 'abc\ndef');
});

test('empty string', () => {
  assert.strictEqual(wrap('', 5), '');
});

test('bad width', () => {
  assert.throws(() => wrap('a', 0), RangeError);
  assert.throws(() => wrap('a', 2.5), RangeError);
  assert.throws(() => wrap('a', '3'), RangeError);
});

test('bad text', () => {
  assert.throws(() => wrap(null, 3), TypeError);
});
