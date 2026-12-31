// The rules behind tests/guards.test.ts (Task 19b): what may not be written in
// the app's code. No test in here.
//
// The code is read with the TypeScript package, not as plain text: comments do
// not count, and quotes or line breaks make no difference. A guard catches
// mistakes. It does not stop somebody who hides a call on purpose.

import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';

import ts from 'typescript';

// The only file that may ask the database for anything, and what it may ask for.
const CALLS = 'lib/manager-api.ts';
const TABLES = ['memberships', 'role_surface_settings', 'agencies'];
const FUNCTIONS = ['list_visits', 'read_visit', 'list_clients_to_schedule', 'my_team', 'add_visit'];

// The only file with a connection, the network and the browser's storage.
const CONNECTION = 'lib/supabase.ts';

// Built by the development server only, never in a real build (Task 12).
const DEV_TEST = /^app\/dev\/sentry-test\/.*\.dev\.tsx?$/;

const NETWORK = ['fetch', 'XMLHttpRequest', 'sendBeacon', 'WebSocket', 'EventSource'];
const STORAGE = ['localStorage', 'sessionStorage', 'indexedDB', 'caches', 'cookie', 'cookieStore'];
// Next would keep data or load pages in advance with these on, or prepare
// reports for its makers. A page's security policy does not work with the first.
const SWITCHED_OFF = ['cacheComponents', 'partialPrefetching', 'agentFeedback'];
// Column names only. Brackets would bring the rows of a linked table with them.
const COLUMNS = /^[a-z_]+(, ?[a-z_]+)*$/;
const RAW_HTML = [
  'dangerouslySetInnerHTML',
  'innerHTML',
  'outerHTML',
  'insertAdjacentHTML',
  'srcDoc',
  'srcdoc',
  'eval',
];

// Everything the app may read from its settings. No other name gets in, so no
// secret can either.
const SETTINGS = [
  'NEXT_PUBLIC_SUPABASE_URL',
  'NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY',
  'NEXT_PUBLIC_SENTRY_DSN',
  'NODE_ENV',
  'NEXT_RUNTIME',
];
// In comments and texts too.
const SECRET = /service_role|sb_secret|service_?key|secret_?key|SERVICE_ROLE/i;

const CODE = /\.[cm]?[jt]sx?$/;
// Not part of the app. Every other folder is read, new ones too.
const NOT_APP = ['node_modules', 'tests', 'docs', 'coverage', 'out', 'build'];

// Every code file under `root`, as "lib/words.ts".
export function appFiles(root: string): string[] {
  const found: string[] = [];
  const walk = (folder: string) => {
    for (const entry of readdirSync(path.join(root, folder), { withFileTypes: true })) {
      const name = folder ? `${folder}/${entry.name}` : entry.name;
      if (entry.name.startsWith('.') || NOT_APP.includes(name)) continue;
      if (entry.isDirectory()) walk(name);
      else if (CODE.test(name) && !name.endsWith('.d.ts')) found.push(name);
    }
  };
  walk('');
  return found.sort();
}

export const readFile = (root: string, file: string) => readFileSync(path.join(root, file), 'utf8');

const isLiteral = (node: ts.Node | undefined): node is ts.StringLiteralLike =>
  node !== undefined && ts.isStringLiteralLike(node);

// "lib/words.ts:12 what is wrong", one line for each problem.
export function problemsIn(file: string, text: string): string[] {
  const source = ts.createSourceFile(file, text, ts.ScriptTarget.Latest, true, kindOf(file));
  const problems = new Set<string>();
  const report = (node: ts.Node, what: string) => {
    const { line } = source.getLineAndCharacterOfPosition(node.getStart(source));
    problems.add(`${file}:${line + 1} ${what}`);
  };

  text.split(/\r?\n/).forEach((line, i) => {
    if (SECRET.test(line)) problems.add(`${file}:${i + 1} the name of a secret key`);
  });

  // The local names of next/link in this file.
  const links = new Set<string>();
  // Next has a function with the same name as our connection to the database.
  const nextConnection = source.statements.some(importsNextConnection);

  // A name, also as ['name'].
  function checkName(node: ts.Node, name: string): void {
    const inConnection = file === CONNECTION;
    const inDevTest = DEV_TEST.test(file);
    if (NETWORK.includes(name) && !inConnection && !(inDevTest && name === 'fetch')) {
      report(node, `${name}: only in ${CONNECTION}`);
    }
    if (STORAGE.includes(name) && !inConnection) report(node, `${name}: only in ${CONNECTION}`);
    if (name === 'createClient' && !inConnection) report(node, `${name}: only in ${CONNECTION}`);
    if (name === 'console' && !inDevTest) report(node, 'console');
    if (RAW_HTML.includes(name)) report(node, `${name}: raw HTML or code from text`);
    if (name === 'generateMetadata') report(node, 'a page title made from data');
    if (name === 'prefetch' && !ts.isJsxAttribute(node.parent)) report(node, 'loading in advance');
    // A call is checked in checkCall. Here: the function without its call.
    if (name === 'rpc' && !isCalled(node)) report(node, 'rpc without a direct call');
    // Only where there is a connection: elsewhere "from" is an ordinary name.
    if (name === 'from' && file === CALLS && !isCalled(node) && isTaken(node)) {
      report(node, 'from without a direct call');
    }
    if (name === 'env' && ts.isBindingElement(node.parent)) report(node, 'process.env taken apart');
    if (name === 'cookies' && !ts.isPropertyAssignment(node.parent)) report(node, 'cookies');
    if (links.has(name) && !isTagOrImport(node)) report(node, `${name}: only as a tag`);
    if (name === 'connection' && ![CALLS, CONNECTION, 'lib/sign-in.ts'].includes(file)) {
      const isNext = nextConnection && isImportOrPlainCall(node);
      if (!isNext) report(node, `the connection: only in ${CALLS}`);
    }
  }

  function checkCall(call: ts.CallExpression): void {
    const name = calledName(call);
    const [first, ...more] = call.arguments;
    if (name === 'rpc') {
      if (file !== CALLS) report(call, `rpc: only in ${CALLS}`);
      if (!isLiteral(first)) report(call, 'rpc: the name is not written out');
      else if (!FUNCTIONS.includes(first.text)) report(call, `rpc: ${first.text} is not allowed`);
      // { get: true } and { head: true }: a call that is repeated by itself.
      if (more.length > 1) report(call, 'rpc: no options');
    }
    if (name === 'from' && !isBuiltInFrom(call)) {
      if (file !== CALLS) report(call, `from: only in ${CALLS}`);
      if (!isLiteral(first)) report(call, 'from: the name is not written out');
      else if (!TABLES.includes(first.text)) report(call, `from: ${first.text} is not allowed`);
      const next = call.parent;
      const reads = ts.isPropertyAccessExpression(next) && next.name.text === 'select';
      if (!reads || !isCalled(next.name)) report(call, 'from: only select(...) may follow');
    }
    if (name === 'select' && file === CALLS) {
      if (more.length > 0) report(call, 'select: no options');
      if (!isLiteral(first)) report(call, 'select: the columns are not written out');
      else if (!COLUMNS.test(first.text)) report(call, 'select: only names of columns');
    }
    // On the connection itself: only these two. Not live updates, not files.
    if (/(^|\.)connection$/.test(ownerOf(call)) && name !== 'from' && name !== 'rpc') {
      report(call, `connection.${name}: only from and rpc`);
    }
    if (name === 'write' && ownerOf(call) === 'document') report(call, 'document.write: raw HTML');
    if (call.expression.kind === ts.SyntaxKind.ImportKeyword || name === 'require') {
      if (isLiteral(first)) checkPackage(call, first.text, false);
      else report(call, 'import: the name is not written out');
    }
  }

  // import ... from, export ... from, import(...) and require(...).
  function checkPackage(node: ts.Node, from: string, typesOnly: boolean): void {
    if (from.startsWith('@supabase/') && file !== CONNECTION && !typesOnly) {
      report(node, `${from}: only its types outside ${CONNECTION}`);
    }
    if (from === 'next/form') report(node, 'next/form loads in advance');
    if (from !== 'next/link') return;
    // Only this way can the links in this file be found.
    const name = ts.isImportDeclaration(node) ? node.importClause?.name : undefined;
    if (name) links.add(name.text);
    else report(node, "next/link: only as import Link from 'next/link'");
  }

  function checkLink(node: ts.JsxOpeningLikeElement): void {
    if (node.tagName.getText(source) === 'title' && node.attributes.properties.length > 0) {
      report(node, 'a page title made from data');
    }
    if (!links.has(node.tagName.getText(source))) return;
    const off = node.attributes.properties.some(
      (one) =>
        ts.isJsxAttribute(one) &&
        one.name.getText(source) === 'prefetch' &&
        one.initializer !== undefined &&
        ts.isJsxExpression(one.initializer) &&
        one.initializer.expression?.kind === ts.SyntaxKind.FalseKeyword,
    );
    if (!off) report(node, 'a link without prefetch={false}');
  }

  // The title of a page stays in the browser's history: fixed words only.
  function checkMetadata(node: ts.Node): void {
    const fixed =
      ts.isObjectLiteralExpression(node) || ts.isPropertyAssignment(node) || isLiteral(node);
    const name = ts.isIdentifier(node) || node.kind === ts.SyntaxKind.FalseKeyword;
    if (!fixed && !name) return report(node, 'a page title made from data');
    if (ts.isPropertyAssignment(node)) return checkMetadata(node.initializer);
    if (ts.isIdentifier(node)) return report(node, 'a page title made from data');
    if (ts.isObjectLiteralExpression(node)) node.properties.forEach(checkMetadata);
  }

  function visit(node: ts.Node): void {
    if (ts.isJsxElement(node) && node.openingElement.tagName.getText(source) === 'title') {
      if (!node.children.every(ts.isJsxText)) report(node, 'a page title made from data');
    }
    if (ts.isVariableDeclaration(node) && node.name.getText(source) === 'metadata') {
      if (node.initializer) checkMetadata(node.initializer);
    }
    if (ts.isPropertyAssignment(node) && SWITCHED_OFF.includes(node.name.getText(source))) {
      if (node.initializer.kind !== ts.SyntaxKind.FalseKeyword) {
        report(node, `${node.name.getText(source)} must be false`);
      }
    }
    if (ts.isIdentifier(node)) checkName(node, node.text);
    if (ts.isElementAccessExpression(node)) {
      if (isLiteral(node.argumentExpression)) checkName(node, node.argumentExpression.text);
    }
    if (ts.isCallExpression(node)) checkCall(node);
    if (ts.isImportDeclaration(node) && isLiteral(node.moduleSpecifier)) {
      checkPackage(node, node.moduleSpecifier.text, node.importClause?.isTypeOnly ?? false);
    }
    if (ts.isExportDeclaration(node) && isLiteral(node.moduleSpecifier)) {
      checkPackage(node, node.moduleSpecifier.text, node.isTypeOnly);
    }
    if (ts.isJsxOpeningElement(node) || ts.isJsxSelfClosingElement(node)) checkLink(node);
    if (ts.isExpressionStatement(node) && isLiteral(node.expression)) {
      const words = node.expression.text;
      if (words.startsWith('use cache') || words === 'use server') report(node, `"${words}"`);
    }
    if (ts.isPropertyAssignment(node) && node.initializer.kind === ts.SyntaxKind.TrueKeyword) {
      const name = node.name.getText(source).replace(/['"]/g, '');
      if (name === 'get' || name === 'head') report(node, `{ ${name}: true }`);
    }
    if (ts.isBinaryExpression(node) && /document(\.title|\[['"`]title['"`]\])$/.test(node.left.getText(source))) {
      report(node, 'a page title made from data');
    }
    if (ts.isNewExpression(node) && node.expression.getText(source) === 'Function') {
      report(node, 'new Function: code from text');
    }
    if (ts.isPropertyAccessExpression(node) && node.name.text === 'env') checkSetting(node);
    if (ts.isElementAccessExpression(node) && isLiteral(node.argumentExpression)) {
      if (node.argumentExpression.text === 'env') checkSetting(node);
    }
    ts.forEachChild(node, visit);
  }

  // process.env.NAME, with a name that is written out and allowed.
  function checkSetting(env: ts.Node): void {
    const { parent } = env;
    const name = ts.isPropertyAccessExpression(parent)
      ? parent.name.text
      : ts.isElementAccessExpression(parent) && isLiteral(parent.argumentExpression)
        ? parent.argumentExpression.text
        : null;
    if (name === null) report(env, 'process.env: the name is not written out');
    else if (!SETTINGS.includes(name)) report(env, `process.env: ${name} is not allowed`);
  }

  visit(source);
  return [...problems];
}

function kindOf(file: string): ts.ScriptKind {
  return /x$/.test(file) ? ts.ScriptKind.TSX : ts.ScriptKind.TS;
}

// a.b(...) and a['b'](...): b. b(...): b.
function calledName(call: ts.CallExpression): string {
  const { expression } = call;
  if (ts.isPropertyAccessExpression(expression)) return expression.name.text;
  if (ts.isElementAccessExpression(expression) && isLiteral(expression.argumentExpression)) {
    return expression.argumentExpression.text;
  }
  return ts.isIdentifier(expression) ? expression.text : '';
}

function ownerOf(call: ts.CallExpression): string {
  const { expression } = call;
  if (ts.isPropertyAccessExpression(expression) || ts.isElementAccessExpression(expression)) {
    return expression.expression.getText();
  }
  return '';
}

const HAVE_OWN_FROM = ['Array', 'Object', 'Uint8Array', 'Iterator'];

const isBuiltInFrom = (call: ts.CallExpression) => HAVE_OWN_FROM.includes(ownerOf(call));

// a.from, a['from'] or const { from } = a. Not the word in an import.
function isTaken(node: ts.Node): boolean {
  if (ts.isElementAccessExpression(node)) return true;
  const { parent } = node;
  if (ts.isBindingElement(parent)) return true;
  if (!ts.isPropertyAccessExpression(parent) || parent.name !== node) return false;
  return !HAVE_OWN_FROM.includes(parent.expression.getText());
}

// import { connection } from 'next/server', also among other names. Not under
// another name, and not only its type.
function importsNextConnection(node: ts.Statement): boolean {
  if (!ts.isImportDeclaration(node) || !isLiteral(node.moduleSpecifier)) return false;
  const { importClause } = node;
  const names = importClause?.namedBindings;
  if (node.moduleSpecifier.text !== 'next/server' || importClause?.isTypeOnly) return false;
  if (names === undefined || !ts.isNamedImports(names)) return false;
  return names.elements.some(
    (one) => one.name.text === 'connection' && !one.propertyName && !one.isTypeOnly,
  );
}

// The name in an import, or name(). Not a.name, a['name'] or { name }.
function isImportOrPlainCall(node: ts.Node): boolean {
  const { parent } = node;
  if (!ts.isIdentifier(node)) return false;
  return ts.isImportSpecifier(parent) || (ts.isCallExpression(parent) && parent.expression === node);
}

// <Link ...>, </Link> and the import itself.
function isTagOrImport(node: ts.Node): boolean {
  const { parent } = node;
  return ts.isImportClause(parent) || ts.isJsxOpeningLikeElement(parent) || ts.isJsxClosingElement(parent);
}

// Is this name (or a.name) what a call calls?
function isCalled(node: ts.Node): boolean {
  let whole = node;
  if (ts.isPropertyAccessExpression(node.parent) && node.parent.name === node) whole = node.parent;
  return ts.isCallExpression(whole.parent) && whole.parent.expression === whole;
}
