// The rules that never bend (Task 19b), checked in every code file of the app:
// only the logged functions give client data, never a secret key, one view = one
// call, nothing kept or printed. The rules themselves: guard-rules.ts.
//
// Each rule is also proved with planted mistakes, and with code that looks alike
// and is fine.

import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';

import { appFiles, problemsIn, readFile } from './guard-rules.ts';

const WEB = fileURLToPath(new URL('..', import.meta.url));

describe('the app', () => {
  it('breaks no rule in any file', () => {
    const files = appFiles(WEB);
    // Did it really look? These must be among them.
    for (const file of ['lib/manager-api.ts', 'lib/supabase.ts', 'app/layout.tsx', 'next.config.ts']) {
      assert.ok(files.includes(file), `${file} was not read`);
    }
    assert.deepEqual(files.flatMap((file) => problemsIn(file, readFile(WEB, file))), []);
  });

  it('Next keeps nothing and loads nothing in advance: said in its settings', () => {
    const text = readFile(WEB, 'next.config.ts');
    for (const name of ['cacheComponents', 'partialPrefetching', 'agentFeedback']) {
      assert.match(text, new RegExp(`^\\s*${name}: false,$`, 'm'));
    }
  });

  it('the example settings hold no secret name, and no value', () => {
    const text = readFile(WEB, '.env.example');
    assert.deepEqual(problemsIn('env.ts', text.replace(/^.*$/gm, '// $&')), []);
    for (const line of text.split(/\r?\n/)) assert.match(line, /^(NEXT_PUBLIC_[A-Z_]+=)?$/);
  });
});

describe('which files are read', () => {
  it('every folder, new ones too, but not the tests or installed packages', () => {
    const root = mkdtempSync(path.join(tmpdir(), 'guards-'));
    try {
      const all = [
        'app/new-page/[id]/page.tsx',
        'brand-new/deep/er/file.js',
        'public/script.mjs',
        'proxy.ts',
        'tests/x.test.ts',
        'node_modules/a/index.js',
        '.next/server.js',
        'types.d.ts',
        'lib/tests/odd.ts',
      ];
      for (const file of all) {
        mkdirSync(path.join(root, path.dirname(file)), { recursive: true });
        writeFileSync(path.join(root, file), '');
      }
      assert.deepEqual(appFiles(root), [
        'app/new-page/[id]/page.tsx',
        'brand-new/deep/er/file.js',
        'lib/tests/odd.ts',
        'proxy.ts',
        'public/script.mjs',
      ]);
    } finally {
      rmSync(root, { recursive: true });
    }
  });
});

const PAGE = 'app/page.tsx';
const API = 'lib/manager-api.ts';

// [what, the file it is in, the code]
const MISTAKES: [string, string, string][] = [
  ['a client table', API, "c.from('visits').select()"],
  ['other quotes', API, 'c.from(`clients`)'],
  ['a line break', API, 'c\n  .from(\n    "visit_notes"\n  )'],
  ['a table name in a variable', API, "const t = 'agencies'; c.from(t)"],
  ['a table name put together', API, "c.from('vis' + 'its')"],
  ['from in square brackets', API, "c['from']('held_records')"],
  ['a table that is not on the list', API, "c.from('sync_probe')"],
  ['a linked table', API, "c.from('agencies').select('name, visits(*)')"],
  ['a linked table by its key', API, "c.from('agencies').select('v:visits!fk(id)')"],
  ['all columns', API, "c.from('memberships').select('*')"],
  ['all columns, not written', API, "c.from('memberships').select()"],
  ['columns in a variable', API, "c.from('memberships').select(columns)"],
  ['changing a row', API, "c.from('memberships').update({ role: 'admin' })"],
  ['deleting rows', API, "c.from('memberships').delete().eq('id', id)"],
  ['adding a row', API, "c.from('agencies').insert({})"],
  ['a table kept for later', API, "const t = c.from('agencies');"],
  ['from passed on', API, "const f = c.from; f('visits')"],
  ['from bound', API, "const f = c.from.bind(c); f('visits')"],
  ['from taken apart', API, 'const { from } = c;'],
  ['live updates', API, "connection.channel('x').subscribe()"],
  ['stored files', API, "ready.connection.storage.from('x')"],
  ['an allowed table in another file', PAGE, "c.from('agencies')"],
  ['a function that is not on the list', API, "c.rpc('read_client', {})"],
  ['a function name in a variable', API, 'c.rpc(name)'],
  ['rpc in square brackets', API, "c['rpc']('cancel_visit')"],
  ['rpc taken apart', API, 'const { rpc } = c;'],
  ['rpc passed on', API, 'const ask = c.rpc; '],
  ['an allowed function in another file', PAGE, "c.rpc('list_visits')"],
  ['the connection in another file', PAGE, 'const { connection } = await signIn.ready();'],
  ["the connection, with Next's import in a comment", PAGE, "// import { connection } from 'next/server'\nconst { connection } = await signIn.ready();"],
  ['the connection, with Next\'s under another name', PAGE, "import { connection as wait } from 'next/server';\nconst { connection } = await signIn.ready();"],
  ['the connection, with something else under its name', PAGE, "import { after as connection } from 'next/server';\nconst a = ready.connection;"],
  ["the connection, with only Next's type", PAGE, "import type { connection } from 'next/server';\nconst a = ready.connection;"],
  ["the connection, with only Next's type among others", PAGE, "import { type connection } from 'next/server';\nconst a = ready.connection;"],
  ["a call on the connection beside Next's own", PAGE, "import { connection } from 'next/server';\nawait connection();\nc.connection.channel('x');"],
  ["the connection under a new name, beside Next's own", PAGE, "import { connection } from 'next/server';\nawait connection();\nconst db = ready.connection;\ndb.channel('x');"],
  ["the connection taken apart, beside Next's own", PAGE, "import { connection } from 'next/server';\nconst { connection: db } = await signIn.ready();"],
  ["the connection in square brackets, beside Next's own", PAGE, "import { connection } from 'next/server';\nconst db = ready['connection'];"],
  ["the connection of something else called, beside Next's own", PAGE, "import { connection } from 'next/server';\nready.connection();"],
  ["Next's own passed on", PAGE, "import { connection } from 'next/server';\nconst db = connection;"],
  ["Next's own in the short form of an object", PAGE, "import { connection } from 'next/server';\nconst all = { connection };"],
  ["the connection as a parameter, beside Next's own", PAGE, "import { connection } from 'next/server';\nconst f = (connection) => connection.channel('x');"],
  ['get: true', API, "c.rpc('list_visits', {}, { get: true })"],
  ['options in a variable', API, "c.rpc('list_visits', {}, options)"],
  ['head: true', API, "c.from('agencies').select('id', { head: true })"],
  ['a secret key name', 'lib/supabase.ts', "const key = 'sb_secret_x'"],
  ['a secret key name in a comment', PAGE, '// use the service_role key'],
  ['a setting that is not on the list', 'proxy.ts', 'process.env.SUPABASE_JWT'],
  ['a setting by a variable', PAGE, 'process.env[name]'],
  ['settings in square brackets', PAGE, "process['env'].JWT"],
  ['settings taken apart', PAGE, 'const { env } = process;'],
  ['all settings at once', PAGE, 'const all = process.env;'],
  ['a second connection', PAGE, "createClient('a', 'b')"],
  ['the Supabase package', PAGE, "import { AuthClient } from '@supabase/supabase-js';"],
  ['the Supabase package for servers', PAGE, "import * as ssr from '@supabase/ssr';"],
  ['the Supabase package passed on', PAGE, "export * from '@supabase/supabase-js';"],
  ['the Supabase package by require', PAGE, "const s = require('@supabase/supabase-js');"],
  ['the Supabase package by import()', PAGE, "await import('@supabase/supabase-js')"],
  ['a package by a variable', PAGE, 'await import(name)'],
  ['fetch', PAGE, "fetch('/x')"],
  ['window.fetch', PAGE, "window.fetch('/x')"],
  ['window["fetch"]', PAGE, 'window["fetch"]("/x")'],
  ['XMLHttpRequest', PAGE, 'new XMLHttpRequest()'],
  ['sendBeacon', PAGE, "navigator.sendBeacon('/x')"],
  ['WebSocket', PAGE, "new WebSocket('wss://x')"],
  ['EventSource', PAGE, "new EventSource('/x')"],
  ['localStorage', 'lib/idle.ts', "localStorage.setItem('a', 'b')"],
  ['sessionStorage', PAGE, 'window.sessionStorage.clear()'],
  ['indexedDB', PAGE, "indexedDB.open('a')"],
  ['a cookie', PAGE, "document.cookie = 'a=b'"],
  ['the browser cache', PAGE, "caches.open('a')"],
  ['console', 'lib/words.ts', "console.log('x')"],
  ['console in square brackets', PAGE, "window['console'].log('x')"],
  ['raw HTML in React', PAGE, 'const a = <p dangerouslySetInnerHTML={{ __html: note }} />;'],
  ['innerHTML', PAGE, 'box.innerHTML = note'],
  ['document.write', PAGE, 'document.write(note)'],
  ['eval', PAGE, 'eval(note)'],
  ['new Function', PAGE, 'new Function(note)'],
  ['use cache', PAGE, "async function f() {\n  'use cache';\n}"],
  ['use cache: private', PAGE, "'use cache: private';"],
  ['use server', PAGE, "'use server';"],
  ['a page title from data', PAGE, 'document.title = visit.clientName'],
  ['a page title in square brackets', PAGE, "document['title'] = name"],
  ['a title tag with data', PAGE, 'const a = <title>{visit.clientName}</title>;'],
  ['a title tag with data as a property', PAGE, 'const a = <title children={visit.clientName} />;'],
  ['a page title in metadata', PAGE, 'export const metadata = { title: name };'],
  ['a page title in metadata, short form', PAGE, 'export const metadata = { title };'],
  ['a page title put together', PAGE, 'export const metadata = { title: { default: `Visit ${name}` } };'],
  ['cookies on the server', 'proxy.ts', "request.cookies.get('a')"],
  ['cookies() on the server', PAGE, "import { cookies } from 'next/headers';"],
  ['Cache Components', 'next.config.ts', 'const c = { cacheComponents: true };'],
  ['Partial Prefetching', 'next.config.ts', 'const c = { partialPrefetching: on };'],
  ['reports for the makers of Next', 'next.config.ts', 'const c = { agentFeedback: true };'],
  ['a page title from the server', PAGE, 'export async function generateMetadata() {}'],
  ['a link', PAGE, "import Link from 'next/link';\nconst a = <Link href='/visit/1'>x</Link>;"],
  ['a link by another name', PAGE, "import Go from 'next/link';\nconst a = <Go href='/' />;"],
  ['a link under another name', PAGE, "import Link from 'next/link';\nconst L = Link;"],
  ['a link without a tag', PAGE, "import Link from 'next/link';\ncreateElement(Link, {});"],
  ['a link passed on', PAGE, "export { default as Go } from 'next/link';"],
  ['a link that says prefetch', PAGE, "import Link from 'next/link';\nconst a = <Link href='/' prefetch />;"],
  ['a link that says prefetch={true}', PAGE, "import Link from 'next/link';\nconst a = <Link href='/' prefetch={true} />;"],
  ['the router loads in advance', PAGE, "router.prefetch('/')"],
  ['a form that loads in advance', PAGE, "import Form from 'next/form';"],
];

describe('every planted mistake is found', () => {
  for (const [what, file, code] of MISTAKES) {
    it(what, () => {
      assert.notDeepEqual(problemsIn(file, code), []);
    });
  }

  it('says where', () => {
    assert.deepEqual(problemsIn(PAGE, "\n\nfetch('/x')"), [
      'app/page.tsx:3 fetch: only in lib/supabase.ts',
    ]);
  });
});

// [what, the file it is in, the code]
const FINE: [string, string, string][] = [
  ['the calls we make', API, "c.rpc('read_visit', { p_visit_id: id }); c.from('agencies').select('name')"],
  ['words in a comment', PAGE, '// never fetch or use localStorage here; console is off'],
  ['words in a text', PAGE, "const a = 'We could not fetch the visit. from(visits)';"],
  ['Array.from', PAGE, 'Array.from(list)'],
  ['only the types of Supabase', PAGE, "import type { SupabaseClient } from '@supabase/supabase-js';"],
  ['a link that waits', PAGE, "import Link from 'next/link';\nconst a = <Link href='/' prefetch={false}>x</Link>;"],
  ['fixed titles', PAGE, "export const metadata: Metadata = { title: 'Kharis Care', robots: { index: false } };"],
  ["Next's own connection()", 'app/layout.tsx', "import { connection } from 'next/server';\nawait connection();"],
  ['the same on several lines', 'app/layout.tsx', "import {\n  connection,\n  NextResponse,\n} from 'next/server';\nawait connection();"],
  ['a field that is called from', 'lib/visit-view.ts', 'const day = all.from;'],
  ['a fixed title tag', PAGE, 'const a = <title>Kharis Care</title>;'],
  ['switched off', 'next.config.ts', 'const c = { cacheComponents: false, experimental: { agentFeedback: false } };'],
  ['the connection file', 'lib/supabase.ts', "createClient(u, k); fetch('/x'); window.localStorage.clear()"],
  ['the development test page', 'app/dev/sentry-test/page.dev.tsx', "console.log('x'); fetch('/x')"],
];

describe('good code is left alone', () => {
  for (const [what, file, code] of FINE) {
    it(what, () => {
      assert.deepEqual(problemsIn(file, code), []);
    });
  }

  it('but the development test page may not become a real page', () => {
    assert.notDeepEqual(problemsIn('app/dev/sentry-test/page.tsx', "console.log('x')"), []);
  });
});
