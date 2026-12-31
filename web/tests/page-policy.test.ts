// What a page may do in the browser (Task 19b, lib/page-policy.ts).

import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { pageHeaders, type PolicyInput } from '../lib/page-policy.ts';

const INPUT: PolicyInput = {
  nonce: 'abc123',
  supabaseUrl: 'https://fake.supabase.co',
  sentryDsn: 'https://fakekey@o1.ingest.de.sentry.io/2',
  development: false,
};

function rules(changes: Partial<PolicyInput> = {}): Record<string, string[]> {
  const policy = pageHeaders({ ...INPUT, ...changes })['Content-Security-Policy'];
  return Object.fromEntries(
    policy.split('; ').map((rule) => {
      const [name, ...values] = rule.split(' ');
      return [name, values];
    }),
  );
}

describe('the policy of a real build', () => {
  it('is exactly this', () => {
    assert.deepEqual(rules(), {
      'default-src': ["'none'"],
      'script-src': ["'self'", "'nonce-abc123'"],
      'style-src': ["'self'", "'nonce-abc123'"],
      'img-src': ["'self'", 'data:'],
      'font-src': ["'self'"],
      'connect-src': ["'self'", 'https://fake.supabase.co', 'https://o1.ingest.de.sentry.io'],
      'object-src': ["'none'"],
      'base-uri': ["'none'"],
      'form-action': ["'none'"],
      'frame-ancestors': ["'none'"],
    });
  });

  it('allows no address that is missing, damaged or outside the EU', () => {
    const self = ["'self'"];
    assert.deepEqual(rules({ supabaseUrl: undefined, sentryDsn: undefined })['connect-src'], self);
    assert.deepEqual(rules({ supabaseUrl: 'fake', sentryDsn: 'x' })['connect-src'], self);
    const outside = { supabaseUrl: 'javascript:1', sentryDsn: 'https://k@o1.ingest.us.sentry.io/2' };
    assert.deepEqual(rules(outside)['connect-src'], self);
  });

  it('never lets the key of Sentry or a path into the policy', () => {
    const { 'Content-Security-Policy': policy } = pageHeaders({
      ...INPUT,
      supabaseUrl: 'https://fake.supabase.co/a;script-src *',
    });
    assert.doesNotMatch(policy, /fakekey|\/a|\*/);
  });
});

describe('the development server', () => {
  it('may build code from text and put styles in the page; the rest is the same', () => {
    assert.deepEqual(rules({ development: true }), {
      ...rules(),
      'script-src': ["'self'", "'nonce-abc123'", "'unsafe-eval'"],
      'style-src': ["'self'", "'unsafe-inline'"],
    });
  });
});

describe('the other headers', () => {
  it('nothing keeps the page, and its address goes nowhere', () => {
    const headers = pageHeaders(INPUT);
    assert.deepEqual(headers, {
      'Content-Security-Policy': headers['Content-Security-Policy'],
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
      'X-Content-Type-Options': 'nosniff',
    });
  });
});
