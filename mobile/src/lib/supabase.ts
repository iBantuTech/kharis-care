// The app's single Supabase client.
//
// The session (access token, refresh token, user) is kept in the phone's
// secure storage (expo-secure-store), split into chunks because large values
// are not safe there (some iOS releases refused values above about 2 KB).
// Nothing in this file logs anything: no token or session may reach a log.

import { createClient } from '@supabase/supabase-js';
import * as SecureStore from 'expo-secure-store';
import { AppState } from 'react-native';

// Characters per chunk. The session JSON is plain ASCII in practice, so this
// stays under the 2 KB that older iOS releases accepted.
const CHUNK_SIZE = 1800;

// Secure-store keys may only use letters, digits, '.', '-' and '_'.
// Supabase's key looks like "sb-<project ref>-auth-token", which fits.
const countKey = (key: string) => `${key}.count`;
const chunkKey = (key: string, index: number) => `${key}.${index}`;

async function readCount(key: string): Promise<number> {
  const raw = await SecureStore.getItemAsync(countKey(key));
  const count = raw === null ? 0 : Number.parseInt(raw, 10);
  return Number.isInteger(count) && count > 0 ? count : 0;
}

async function removeChunks(key: string, from: number, to: number): Promise<void> {
  for (let i = from; i < to; i++) {
    await SecureStore.deleteItemAsync(chunkKey(key, i));
  }
}

const chunkedSecureStorage = {
  async getItem(key: string): Promise<string | null> {
    const count = await readCount(key);
    if (count === 0) return null;
    const parts: string[] = [];
    for (let i = 0; i < count; i++) {
      const part = await SecureStore.getItemAsync(chunkKey(key, i));
      // A missing piece means the value is broken: treat it as "no session",
      // so the user simply signs in again.
      if (part === null) return null;
      parts.push(part);
    }
    return parts.join('');
  },

  async setItem(key: string, value: string): Promise<void> {
    const previousCount = await readCount(key);
    const count = Math.max(1, Math.ceil(value.length / CHUNK_SIZE));
    for (let i = 0; i < count; i++) {
      await SecureStore.setItemAsync(
        chunkKey(key, i),
        value.slice(i * CHUNK_SIZE, (i + 1) * CHUNK_SIZE),
      );
    }
    await SecureStore.setItemAsync(countKey(key), String(count));
    // Delete leftover pieces from a longer earlier value.
    await removeChunks(key, count, previousCount);
  },

  async removeItem(key: string): Promise<void> {
    const count = await readCount(key);
    await SecureStore.deleteItemAsync(countKey(key));
    await removeChunks(key, 0, count);
  },
};

function requireEnv(name: string, value: string | undefined): string {
  if (!value) {
    // Names the missing variable only, never a value.
    throw new Error(`Missing ${name}. Add it to mobile/.env.local and restart Metro.`);
  }
  return value;
}

// EXPO_PUBLIC_ variables must be read with these exact literal names,
// because Expo replaces them at build time.
const supabaseUrl = requireEnv('EXPO_PUBLIC_SUPABASE_URL', process.env.EXPO_PUBLIC_SUPABASE_URL);
const supabaseKey = requireEnv(
  'EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY',
  process.env.EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY,
);

export const supabase = createClient(supabaseUrl, supabaseKey, {
  auth: {
    storage: chunkedSecureStorage,
    persistSession: true,
    autoRefreshToken: true,
    // No web sign-in links on a phone.
    detectSessionInUrl: false,
  },
});

// Refresh the token only while the app is on screen (Supabase's documented
// React Native pattern). In the background the refresh timer is stopped.
AppState.addEventListener('change', (state) => {
  if (state === 'active') {
    supabase.auth.startAutoRefresh();
  } else {
    supabase.auth.stopAutoRefresh();
  }
});
