// Run with: node videos/tools/test_web_version_cleanup.cjs
// Exercise the actual browser source with a minimal DOM and conditional server.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname, '../static/app.js'), 'utf8');

class Element {
  constructor() {
    const classes = new Set();
    this.classList = {
      add(name) { classes.add(name); },
      remove(name) { classes.delete(name); },
      contains(name) { return classes.has(name); },
      toggle(name, enabled = !classes.has(name)) {
        if (enabled) classes.add(name); else classes.delete(name);
      }
    };
    this.handlers = new Map();
    this.queries = new Map();
    this.children = [];
    this.style = {};
    this.value = '';
    this.textContent = '';
    this.playCalls = 0;
    this.paused = true;
  }
  set innerHTML(value) { this.html = value; this.children = []; this.queries.clear(); }
  get innerHTML() { return this.html || ''; }
  addEventListener(type, callback) { this.handlers.set(type, callback); }
  querySelector(selector) {
    if (!this.queries.has(selector)) this.queries.set(selector, new Element());
    return this.queries.get(selector);
  }
  appendChild(child) { this.children.push(child); }
  scrollIntoView() {}
  play() { this.playCalls++; this.paused = false; return Promise.resolve(); }
  pause() { this.paused = true; }
  removeAttribute(name) { delete this[name]; }
  load() {}
}

function video(name, generation) {
  return {
    name, version: generation.repeat(64), size: 16, contentType: 'video/mp4',
    url: '/api/stream/' + encodeURIComponent(name),
    downloadUrl: '/api/download/' + encodeURIComponent(name)
  };
}

function response(status, data, values = {}) {
  const headers = new Map(Object.entries(values).map(([key, value]) => [key.toLowerCase(), value]));
  return {
    status, ok: status >= 200 && status < 300,
    headers: { get(name) { return headers.get(name.toLowerCase()) || null; } },
    async json() { return data; }
  };
}

async function app(initialVideos) {
  const elements = new Map();
  const server = { catalog: initialVideos, beforeDelete: null, calls: [], deleted: [] };
  const context = {
    document: {
      getElementById(id) {
        if (!elements.has(id)) elements.set(id, new Element());
        return elements.get(id);
      },
      createElement() { return new Element(); },
      addEventListener() {}, body: new Element()
    },
    confirm() { return true; },
    setTimeout() { return 0; }, clearTimeout() {}, setInterval() { return 0; }, clearInterval() {},
    async fetch(url, options = {}) {
      if (url === '/api/videos') {
        return response(200, { videos: server.catalog.map(item => ({ ...item })) });
      }
      const request = { method: options.method, url, match: options.headers?.['If-Match'] };
      server.calls.push(request);
      if (request.method === 'DELETE' && server.beforeDelete) await server.beforeDelete(request);
      const prefix = request.method === 'HEAD' ? '/api/download/' : '/api/videos/';
      assert.ok(url.startsWith(prefix), 'unexpected mutation route: ' + url);
      const name = decodeURIComponent(url.slice(prefix.length));
      const current = server.catalog.find(item => item.name === name);
      const headers = { 'X-Nice-Video-Version': '1' };
      if (!current) return response(404, { error: 'missing' }, headers);
      headers.ETag = '"' + current.version + '"';
      if (request.match !== headers.ETag) return response(412, { error: 'changed' }, headers);
      if (request.method === 'HEAD') return response(200, {}, headers);
      assert.equal(request.method, 'DELETE');
      server.deleted.push({ ...current });
      server.catalog = server.catalog.filter(item => item !== current);
      return response(200, { deleted: current.name, version: current.version }, headers);
    }
  };
  vm.createContext(context);
  vm.runInContext(source, context, { filename: 'app.js' });
  await new Promise(setImmediate); // Finish the page's initial loadVideos().
  const evaluate = code => vm.runInContext(code, context);
  const click = element => element.handlers.get('click')({ stopPropagation() {} });
  return {
    server, elements, evaluate,
    play(index) { evaluate('openWatch(' + index + ')'); },
    refresh() { return evaluate('loadVideos()'); },
    toolbarDelete() { return click(elements.get('watchDelete')); },
    cardDelete(index) { return click(elements.get('grid').children[index].querySelector('[data-act="delete"]')); },
    sidebarDelete(index) { return click(elements.get('watchList').children[index].querySelector('.wi-del')); },
    current() { return evaluate('currentWatchVideo'); },
    index() { return evaluate('currentWatchIndex'); }
  };
}

const tests = [
  ['playing A keeps its snapshot after a same-name B refresh and tab switches', async () => {
    const first = video('same.mp4', 'a');
    const replacement = video('same.mp4', 'b');
    const page = await app([first]);
    page.play(0);
    const selected = page.current();
    assert.ok(Object.isFrozen(selected));
    page.server.catalog = [replacement];
    await page.refresh();
    assert.equal(page.current(), selected);
    assert.equal(page.index(), -1, 'B must not be marked as the currently playing A');
    page.evaluate('switchTab("library"); switchTab("watch")');
    assert.equal(page.current(), selected);
    await page.toolbarDelete();
    assert.deepEqual(page.server.calls.map(call => [call.method, call.match]), [['HEAD', '"' + first.version + '"']]);
    assert.equal(page.server.deleted.length, 0);
    assert.equal(page.server.catalog[0].version, replacement.version);
    assert.equal(page.current(), selected);
  }],
  ['replacement between HEAD and DELETE is sent the original A validator and survives 412', async () => {
    const first = video('same.mp4', 'a');
    const replacement = video('same.mp4', 'b');
    const page = await app([first]);
    page.play(0);
    page.server.beforeDelete = () => { page.server.catalog = [replacement]; };
    await page.toolbarDelete();
    assert.deepEqual(page.server.calls.map(call => [call.method, call.match]), [
      ['HEAD', '"' + first.version + '"'], ['DELETE', '"' + first.version + '"']
    ]);
    assert.equal(page.server.deleted.length, 0);
    assert.equal(page.server.catalog[0].version, replacement.version);
    assert.equal(page.current().version, first.version);
  }],
  ['normal toolbar deletion retains the next original version', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const page = await app([first, next]);
    page.play(0);
    await page.toolbarDelete();
    assert.deepEqual(page.server.deleted.map(item => item.name), ['first.mp4']);
    assert.equal(page.current().name, next.name);
    assert.equal(page.current().version, next.version);
    assert.equal(page.index(), 0);
  }],
  ['insertion during deletion does not reuse the old numeric index', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const inserted = video('inserted.mp4', 'c');
    const page = await app([first, next]);
    page.play(0);
    page.server.beforeDelete = () => { page.server.catalog = [inserted, first, next]; };
    await page.toolbarDelete();
    assert.equal(page.current().version, next.version);
    assert.equal(page.index(), 1);
    assert.deepEqual(page.server.deleted.map(item => item.version), [first.version]);
  }],
  ['replacement of the next item cannot become an automatic playback successor', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const replacement = video('next.mp4', 'c');
    const page = await app([first, next]);
    page.play(0);
    page.server.beforeDelete = () => { page.server.catalog = [first, replacement]; };
    await page.toolbarDelete();
    assert.equal(page.current(), null);
    assert.equal(page.index(), -1);
    assert.equal(page.server.catalog[0].version, replacement.version);
  }],
  ['a user playback change while deletion is pending is preserved', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const selected = video('selected.mp4', 'c');
    const page = await app([first, next, selected]);
    page.play(0);
    page.server.beforeDelete = () => { page.play(2); };
    await page.toolbarDelete();
    assert.equal(page.current().version, selected.version);
    assert.equal(page.index(), 1);
  }],
  ['card and sidebar deletion keep an unrelated playback unchanged', async () => {
    for (const method of ['cardDelete', 'sidebarDelete']) {
      const playing = video('playing.mp4', 'a');
      const target = video('target.mp4', 'b');
      const page = await app([playing, target]);
      page.play(0);
      const selected = page.current();
      await page[method](1);
      assert.deepEqual(page.server.deleted.map(item => item.version), [target.version]);
      assert.equal(page.current(), selected);
      assert.equal(page.index(), 0);
    }
  }],
  ['deleting the only video clears the player and cannot issue another delete', async () => {
    const first = video('first.mp4', 'a');
    const page = await app([first]);
    page.play(0);
    await page.toolbarDelete();
    assert.equal(page.current(), null);
    assert.equal(page.index(), -1);
    assert.equal(page.elements.get('watchVideo').src, undefined);
    const count = page.server.calls.length;
    await page.toolbarDelete();
    assert.equal(page.server.calls.length, count);
  }],
  ['deleting a paused current video from its library card cannot start hidden playback', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const page = await app([first, next]);
    page.play(0);
    page.evaluate('switchTab("library")');
    const player = page.elements.get('watchVideo');
    const count = player.playCalls;
    assert.ok(player.paused);
    await page.cardDelete(0);
    assert.equal(page.server.deleted.length, 1);
    assert.equal(player.playCalls, count);
    assert.ok(player.paused);
    assert.equal(page.current(), null);
  }],
  ['switching to the library during a toolbar delete prevents background playback', async () => {
    const first = video('first.mp4', 'a');
    const next = video('next.mp4', 'b');
    const page = await app([first, next]);
    page.play(0);
    const player = page.elements.get('watchVideo');
    const count = player.playCalls;
    page.server.beforeDelete = () => { page.evaluate('switchTab("library")'); };
    await page.toolbarDelete();
    assert.equal(page.server.deleted.length, 1);
    assert.equal(player.playCalls, count);
    assert.ok(player.paused);
    assert.equal(page.current(), null);
  }]
];

(async () => {
  for (const [name, test] of tests) {
    await test();
    console.log('PASS ' + name);
  }
  console.log('Passed ' + tests.length + ' web video version cleanup checks.');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
