import { genericCatalogError } from '@/items/errors';
import { supabase } from '@/lib/supabase';

/**
 * The finish time of the newest sync run that ended well. Same rows and same
 * rule as the sales page has always used: the owner can read `pos_sync_runs`.
 */
export async function loadLastSyncAt(): Promise<string | null> {
  if (!supabase) throw new Error(genericCatalogError);
  const { data, error } = await supabase
    .schema('app')
    .from('pos_sync_runs')
    .select('finished_at')
    .eq('status', 'ok')
    .not('finished_at', 'is', null)
    .order('finished_at', { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error(genericCatalogError);
  const finished = data?.finished_at ?? null;
  if (finished !== null && (typeof finished !== 'string' || finished === '')) {
    throw new Error(genericCatalogError);
  }
  return finished;
}
