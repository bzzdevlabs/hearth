// Small Markdown renderer that builds DOM nodes (never HTML strings).
// Input is untrusted. Only createElement/createTextNode/textContent are used.
// Tolerates unterminated fences and half-written constructs (text is rendered while still streaming).

const h = (tag, cls) => { const e = document.createElement(tag); if (cls) e.className = cls; return e; };

export function safeHref(url) {
  try {
    const u = new URL(url);
    return u.protocol === 'http:' || u.protocol === 'https:' ? u.href : null;
  } catch { return null; }
}

function makeLink(href, label) {
  const a = h('a');
  a.href = href;
  a.rel = 'noopener noreferrer';
  a.target = '_blank';
  if (typeof label === 'string') a.textContent = label; else a.append(label);
  return a;
}

// ---------- inline ----------

const PUNCT = /[!-/:-@[-`{-~]/;
const isAlnum = (c) => !!c && /[\p{L}\p{N}]/u.test(c);

function findClose(s, from, marker) {
  // index of the next `marker` at/after `from` not preceded by a backslash and not at an empty position
  for (let i = from; i < s.length; i++) {
    if (s[i] === '\\') { i++; continue; }
    if (s.startsWith(marker, i)) {
      if (marker.length === 1 && (s[i + 1] === marker || s[i - 1] === marker)) { if (s[i + 1] === marker) i++; continue; }
      return i;
    }
  }
  return -1;
}

export function renderInline(src, parent, depth = 0) {
  let buf = '';
  const flush = () => { if (buf) { parent.append(document.createTextNode(buf)); buf = ''; } };
  const s = src;
  let i = 0;
  while (i < s.length) {
    const c = s[i];

    if (c === '\\') {
      if (s[i + 1] === '\n') { flush(); parent.append(h('br')); i += 2; continue; }
      if (i + 1 < s.length && PUNCT.test(s[i + 1])) { buf += s[i + 1]; i += 2; continue; }
      buf += c; i++; continue;
    }

    if (c === '\n') {
      if (buf.endsWith('  ')) { buf = buf.replace(/ +$/, ''); flush(); parent.append(h('br')); }
      else { buf = buf.replace(/ +$/, '') + ' '; }
      i++; continue;
    }

    if (c === '`') {
      let n = 1; while (s[i + n] === '`') n++;
      const fence = '`'.repeat(n);
      let j = i + n, found = -1;
      while (j < s.length) {
        const k = s.indexOf(fence, j);
        if (k < 0) break;
        if (s[k + n] === '`' || s[k - 1] === '`') { j = k + 1; while (s[j] === '`') j++; continue; }
        found = k; break;
      }
      if (found > 0) {
        flush();
        let code = s.slice(i + n, found).replace(/\n/g, ' ');
        if (code.length > 2 && code.startsWith(' ') && code.endsWith(' ') && code.trim()) code = code.slice(1, -1);
        const e = h('code'); e.textContent = code; parent.append(e);
        i = found + n; continue;
      }
      buf += fence; i += n; continue;
    }

    if (depth < 6) {
      if (c === '!' && s[i + 1] === '[') {
        // images are never fetched: render the alt text as plain text (and the link target is not followed)
        const m = parseLinkAt(s, i + 1);
        if (m) { buf += m.label || 'image'; i = m.end; continue; }
      }
      if (c === '[') {
        const m = parseLinkAt(s, i);
        if (m) {
          flush();
          const href = safeHref(m.url);
          if (href) { const a = makeLink(href, document.createDocumentFragment()); renderInline(m.label, a, depth + 1); parent.append(a); }
          else renderInline(m.label, parent, depth + 1);
          i = m.end; continue;
        }
      }
      if (c === '<') {
        const m = /^<(https?:\/\/[^\s<>]+)>/i.exec(s.slice(i, i + 2000));
        if (m) { const href = safeHref(m[1]); if (href) { flush(); parent.append(makeLink(href, m[1])); i += m[0].length; continue; } }
      }
      if ((c === '*' || c === '_' || c === '~') && s[i + 1] === c && !(c === '~' && s[i + 2] === '~')) {
        const marker = c + c;
        const close = findClose(s, i + 2, marker);
        const inner = close > 0 ? s.slice(i + 2, close) : '';
        const okLeft = c !== '_' || !isAlnum(s[i - 1]);
        if (close > i + 2 && inner.trim() && !/^\s/.test(inner) && okLeft) {
          flush();
          const e = h(c === '~' ? 'del' : 'strong');
          renderInline(inner, e, depth + 1); parent.append(e);
          i = close + 2; continue;
        }
        buf += marker; i += 2; continue;
      }
      if ((c === '*' || c === '_') && s[i + 1] !== c) {
        const close = findClose(s, i + 1, c);
        const inner = close > 0 ? s.slice(i + 1, close) : '';
        const okLeft = c === '*' || !isAlnum(s[i - 1]);
        const okRight = c === '*' || !isAlnum(s[close + 1]);
        if (close > i + 1 && inner.trim() && !/^\s/.test(inner) && !/\s$/.test(inner) && okLeft && okRight) {
          flush();
          const e = h('em'); renderInline(inner, e, depth + 1); parent.append(e);
          i = close + 1; continue;
        }
        buf += c; i++; continue;
      }
    }

    if (c === 'h' && (s.startsWith('http://', i) || s.startsWith('https://', i)) && !isAlnum(s[i - 1])) {
      const m = /^https?:\/\/[^\s<>]+/i.exec(s.slice(i, i + 2000));
      if (m) {
        let url = m[0];
        while (/[.,;:!?'"\])*_~]$/.test(url) && !(url.endsWith(')') && url.split('(').length >= url.split(')').length)) url = url.slice(0, -1);
        const href = safeHref(url);
        if (href && url.length > 8) { flush(); parent.append(makeLink(href, url)); i += url.length; continue; }
      }
    }

    buf += c; i++;
  }
  flush();
}

// [label](url "title") starting at s[i] === '['
function parseLinkAt(s, i) {
  let depth = 0, j = i;
  for (; j < s.length; j++) {
    const c = s[j];
    if (c === '\\') { j++; continue; }
    if (c === '`') { const k = s.indexOf('`', j + 1); if (k > 0) { j = k; continue; } }
    if (c === '[') depth++;
    else if (c === ']') { depth--; if (depth === 0) break; }
  }
  if (j >= s.length || s[j + 1] !== '(') return null;
  const label = s.slice(i + 1, j);
  let k = j + 2, parens = 1, url = '';
  if (s[k] === '<') {
    const e = s.indexOf('>', k);
    if (e < 0) return null;
    url = s.slice(k + 1, e); k = e + 1;
    while (s[k] === ' ') k++;
    if (s[k] === '"') { const q = s.indexOf('"', k + 1); if (q < 0) return null; k = q + 1; }
    if (s[k] !== ')') return null;
    return { label, url, end: k + 1 };
  }
  let start = k;
  for (; k < s.length; k++) {
    const c = s[k];
    if (c === '\\') { k++; continue; }
    if (c === '(') parens++;
    else if (c === ')') { parens--; if (parens === 0) break; }
    else if (/\s/.test(c)) break;
  }
  url = s.slice(start, k);
  if (/\s/.test(s[k] || '')) {
    while (/\s/.test(s[k] || '')) k++;
    const q = s[k];
    if (q === '"' || q === "'") { const e = s.indexOf(q, k + 1); if (e < 0) return null; k = e + 1; while (/\s/.test(s[k] || '')) k++; }
    if (s[k] !== ')') return null;
  } else if (s[k] !== ')') return null;
  if (!url) return null;
  return { label, url: url.replace(/\\(.)/g, '$1'), end: k + 1 };
}

// ---------- blocks ----------

const RE_FENCE = /^ {0,3}(`{3,}|~{3,})\s*([^`\s]*)[^`]*$/;
const RE_HEADING = /^ {0,3}(#{1,6})(?:\s+(.*?))?(?:\s+#+)?\s*$/;
const RE_HR = /^ {0,3}([-*_])(?:\s*\1){2,}\s*$/;
const RE_QUOTE = /^ {0,3}>/;
const RE_LI = /^( *)([-*+]|\d{1,9}[.)])( +|$)(.*)$/;
const RE_TSEP = /^\s*\|?\s*:?-{1,}:?\s*(\|\s*:?-{1,}:?\s*)*\|?\s*$/;

const isBlank = (l) => !l.trim();
const indentOf = (l) => { const m = /^ */.exec(l)[0].length; return m; };

function splitRow(line) {
  let t = line.trim();
  if (t.startsWith('|')) t = t.slice(1);
  const cells = [];
  let cur = '';
  for (let i = 0; i < t.length; i++) {
    const c = t[i];
    if (c === '\\' && t[i + 1] === '|') { cur += '|'; i++; }
    else if (c === '`') { const e = t.indexOf('`', i + 1); if (e > 0) { cur += t.slice(i, e + 1); i = e; } else cur += c; }
    else if (c === '|') { cells.push(cur.trim()); cur = ''; }
    else cur += c;
  }
  if (cur.trim() || !line.trim().endsWith('|')) cells.push(cur.trim());
  return cells;
}

function startsBlock(lines, i) {
  const l = lines[i];
  return RE_FENCE.test(l) || RE_HEADING.test(l) || RE_HR.test(l) || RE_QUOTE.test(l) || (RE_LI.test(l) && RE_LI.exec(l)[3] !== '') ||
    isTableStart(lines, i);
}

function isTableStart(lines, i) {
  return i + 1 < lines.length && lines[i].includes('|') && RE_TSEP.test(lines[i + 1]) && lines[i + 1].includes('-') &&
    (lines[i + 1].includes('|') || lines[i].trim().startsWith('|')) && splitRow(lines[i]).length >= 1;
}

function copyButton(getText) {
  const b = h('button', 'copy');
  b.type = 'button';
  b.textContent = 'Copy';
  b.addEventListener('click', async () => {
    const text = getText();
    let ok = false;
    try { await navigator.clipboard.writeText(text); ok = true; } catch {
      try {
        const ta = h('textarea'); ta.value = text; ta.setAttribute('readonly', ''); ta.className = 'offscreen';
        document.body.append(ta); ta.select(); ok = document.execCommand('copy'); ta.remove();
      } catch { ok = false; }
    }
    b.textContent = ok ? 'Copied' : 'Copy failed';
    setTimeout(() => { b.textContent = 'Copy'; }, 1500);
  });
  return b;
}

function codeBlock(lang, text) {
  const box = h('div', 'codeblock');
  const head = h('div', 'codehead');
  const label = h('span', 'lang');
  label.textContent = lang || 'text';
  head.append(label, copyButton(() => text));
  const pre = h('pre');
  const code = h('code');
  code.textContent = text;
  pre.append(code);
  box.append(head, pre);
  return box;
}

function parseBlocks(lines, out, depth) {
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (isBlank(line)) { i++; continue; }

    let m = RE_FENCE.exec(line);
    if (m) {
      const fence = m[1], lang = m[2];
      const open = indentOf(line);
      const body = [];
      i++;
      while (i < lines.length) {
        const t = lines[i].trim();
        if (t.length >= fence.length && t[0] === fence[0] && /^(`+|~+)$/.test(t) && t.length >= fence.length) { i++; break; }
        body.push(lines[i].replace(new RegExp('^ {0,' + Math.min(open, 3) + '}'), ''));
        i++;
      }
      out.append(codeBlock(lang, body.join('\n')));
      continue;
    }

    m = RE_HEADING.exec(line);
    if (m) {
      const e = h('h' + Math.min(6, m[1].length), 'md-h');
      renderInline(m[2] || '', e);
      out.append(e); i++; continue;
    }

    if (RE_HR.test(line)) { out.append(h('hr')); i++; continue; }

    if (RE_QUOTE.test(line)) {
      const inner = [];
      while (i < lines.length && (RE_QUOTE.test(lines[i]) || (!isBlank(lines[i]) && inner.length && !startsBlock(lines, i) && !isBlank(inner[inner.length - 1])))) {
        inner.push(lines[i].replace(/^ {0,3}> ?/, ''));
        i++;
      }
      const q = h('blockquote');
      if (depth < 8) parseBlocks(inner, q, depth + 1); else q.textContent = inner.join('\n');
      out.append(q); continue;
    }

    if (isTableStart(lines, i)) {
      const head = splitRow(lines[i]);
      const aligns = splitRow(lines[i + 1]).map((c) => (c.startsWith(':') && c.endsWith(':') ? 'center' : c.endsWith(':') ? 'right' : c.startsWith(':') ? 'left' : ''));
      i += 2;
      const rows = [];
      while (i < lines.length && !isBlank(lines[i]) && lines[i].includes('|')) { rows.push(splitRow(lines[i])); i++; }
      const wrap = h('div', 'tablewrap');
      const table = h('table');
      const thead = h('thead'), tr = h('tr');
      head.forEach((c, k) => { const th = h('th'); if (aligns[k]) th.className = 'a-' + aligns[k]; renderInline(c, th); tr.append(th); });
      thead.append(tr); table.append(thead);
      const tbody = h('tbody');
      for (const r of rows) {
        const row = h('tr');
        for (let k = 0; k < head.length; k++) { const td = h('td'); if (aligns[k]) td.className = 'a-' + aligns[k]; renderInline(r[k] || '', td); row.append(td); }
        tbody.append(row);
      }
      table.append(tbody); wrap.append(table); out.append(wrap);
      continue;
    }

    m = RE_LI.exec(line);
    if (m && m[3] !== '' && depth < 8) { i = parseList(lines, i, out, depth); continue; }

    // paragraph
    const para = [line];
    i++;
    while (i < lines.length && !isBlank(lines[i]) && !startsBlock(lines, i)) { para.push(lines[i]); i++; }
    const p = h('p');
    renderInline(para.map((l) => l.replace(/^\s+/, '')).join('\n').replace(/\s+$/, ''), p);
    out.append(p);
  }
}

function parseList(lines, i, out, depth) {
  const first = RE_LI.exec(lines[i]);
  const baseIndent = first[1].length;
  const ordered = /\d/.test(first[2][0]);
  const list = h(ordered ? 'ol' : 'ul');
  if (ordered) { const n = parseInt(first[2], 10); if (n !== 1) list.start = n; }
  let anyTask = false;

  while (i < lines.length) {
    const m = RE_LI.exec(lines[i]);
    if (!m || m[3] === '' || m[1].length > baseIndent + 1 || m[1].length < baseIndent) break;
    if ((/\d/.test(m[2][0])) !== ordered) break;
    const contentOffset = m[1].length + m[2].length + Math.max(1, Math.min(4, m[3].length));
    const body = [m[4]];
    i++;
    while (i < lines.length) {
      const l = lines[i];
      if (isBlank(l)) {
        // blank line: continues the item only if the next non-blank line is indented under it
        let j = i; while (j < lines.length && isBlank(lines[j])) j++;
        if (j < lines.length && indentOf(lines[j]) >= contentOffset) { for (; i < j; i++) body.push(''); continue; }
        break;
      }
      const ind = indentOf(l);
      if (ind >= contentOffset || (ind > baseIndent + 1)) { body.push(l.slice(Math.min(ind, contentOffset))); i++; continue; }
      const lm = RE_LI.exec(l);
      if (lm && lm[3] !== '') break;
      if (startsBlock(lines, i) || isBlank(body[body.length - 1])) break;
      body.push(l.trim()); i++; // lazy continuation
    }
    const li = h('li');
    let text0 = body[0];
    const t = /^\[([ xX])\]\s+/.exec(text0);
    if (t) {
      anyTask = true;
      const cb = h('input'); cb.type = 'checkbox'; cb.disabled = true; cb.checked = t[1] !== ' ';
      cb.setAttribute('aria-label', cb.checked ? 'done' : 'not done');
      li.className = 'task'; li.append(cb);
      body[0] = text0.slice(t[0].length);
    }
    const holder = document.createDocumentFragment();
    parseBlocks(body, holder, depth + 1);
    // tight item: unwrap a leading paragraph
    const firstChild = holder.firstChild;
    if (firstChild && firstChild.nodeName === 'P') { while (firstChild.firstChild) li.append(firstChild.firstChild); firstChild.remove(); }
    li.append(holder);
    list.append(li);
    while (i < lines.length && isBlank(lines[i]) && i + 1 < lines.length && RE_LI.test(lines[i + 1]) && RE_LI.exec(lines[i + 1])[1].length === baseIndent && /\d/.test(RE_LI.exec(lines[i + 1])[2][0]) === ordered) i++;
  }
  if (anyTask) list.classList.add('tasks');
  out.append(list);
  return i;
}

export function renderMarkdown(text) {
  const frag = document.createDocumentFragment();
  const lines = String(text ?? '').replace(/\r\n?/g, '\n').replace(/\t/g, '    ').split('\n');
  parseBlocks(lines, frag, 0);
  return frag;
}
