import { beforeEach, describe, expect, it, vi } from 'vitest';
import { supabase } from '@/lib/supabase';
import { loadLastSyncAt } from '@/sync/api';

type Result = { data: { finished_at: unknown } | null; error: unknown };

const chain = vi.hoisted(() => {
  const calls: string[] = [];
  const state: { result: unknown } = { result: null };
  const builder: Record<string, unknown> = {};
  for (const name of ['select', 'eq', 'not', 'order', 'limit']) {
    builder[name] = (...args: unknown[]) => {
      calls.push(`${name}(${args.map(String).join(',')})`);
      return builder;
    };
  }
  builder.maybeSingle = () => {
    calls.push('maybeSingle()');
    return Promise.resolve(state.result);
  };
  return { calls, state, builder };
});

vi.mock('@/lib/supabase', () => ({
  supabase: {
    schema: (name: string) => {
      chain.calls.push(`schema(${name})`);
      return {
        from: (table: string) => {
          chain.calls.push(`from(${table})`);
          return chain.builder;
        },
      };
    },
  },
}));

function answer(result: Result): void {
  chain.state.result = result;
}

describe('loadLastSyncAt', () => {
  beforeEach(() => {
    chain.calls.length = 0;
  });

  it('reads the newest run that ended well, from the rows the owner can read', async () => {
    answer({ data: { finished_at: '2026-12-16T10:00:00.000Z' }, error: null });
    await expect(loadLastSyncAt()).resolves.toBe('2026-12-16T10:00:00.000Z');
    expect(chain.calls).toEqual([
      'schema(app)',
      'from(pos_sync_runs)',
      'select(finished_at)',
      'eq(status,ok)',
      'not(finished_at,is,null)',
      'order(finished_at,[object Object])',
      'limit(1)',
      'maybeSingle()',
    ]);
    expect(supabase).not.toBeNull();
  });

  it('gives null when there is no such run', async () => {
    answer({ data: null, error: null });
    await expect(loadLastSyncAt()).resolves.toBeNull();
  });

  it('refuses an error and a value that is not a time string', async () => {
    answer({ data: null, error: { message: 'x' } });
    await expect(loadLastSyncAt()).rejects.toThrow();
    answer({ data: { finished_at: 5 }, error: null });
    await expect(loadLastSyncAt()).rejects.toThrow();
  });
});
