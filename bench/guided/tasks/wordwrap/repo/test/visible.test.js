'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { wrap } = require('../wrap.js');

test('wraps at spaces', () => {
  assert.strictEqual(wrap('the quick brown fox', 10), 'the quick\nbrown fox');
});

test('short text unchanged', () => {
  assert.strictEqual(wrap('hi there', 20), 'hi there');
});
