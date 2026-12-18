// Tells the test run what's on the page, every time it changes. All values are plain text.
const run = new URLSearchParams(location.search).get('run') || '0';
let count = 0, last = '';
function report(state) {
  const body = JSON.stringify({ run, n: ++count, state: Object.fromEntries(Object.entries(state).map(([k, v]) => [k, String(v)])) });
  const now = body.replace(/"n":\d+/, '');
  if (now === last) return;
  last = now;
  fetch('/state', { method: 'POST', body, keepalive: true });
}
const $ = (q) => document.querySelector(q);
