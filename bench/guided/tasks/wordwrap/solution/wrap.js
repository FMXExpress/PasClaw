'use strict';

function wrapLine(line, width) {
  const out = [];
  let cur = '';
  for (let word of line.split(' ').filter((w) => w !== '')) {
    while (word.length > width) {
      if (cur) { out.push(cur); cur = ''; }
      out.push(word.slice(0, width));
      word = word.slice(width);
    }
    if (!word) continue;
    if (!cur) cur = word;
    else if (cur.length + 1 + word.length <= width) cur += ' ' + word;
    else { out.push(cur); cur = word; }
  }
  if (cur) out.push(cur);
  return out.join('\n');
}

function wrap(text, width) {
  if (typeof text !== 'string') throw new TypeError('text must be a string');
  if (!Number.isInteger(width) || width < 1) throw new RangeError('width must be an integer >= 1');
  return text.split('\n').map((l) => wrapLine(l, width)).join('\n');
}

module.exports = { wrap };
