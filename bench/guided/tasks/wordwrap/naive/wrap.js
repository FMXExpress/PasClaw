'use strict';

function wrap(text, width) {
  const lines = [];
  let cur = '';
  for (const word of text.split(' ')) {
    if (cur && (cur + ' ' + word).length > width) { lines.push(cur); cur = word; }
    else cur = cur ? cur + ' ' + word : word;
  }
  lines.push(cur);
  return lines.join('\n');
}

module.exports = { wrap };
