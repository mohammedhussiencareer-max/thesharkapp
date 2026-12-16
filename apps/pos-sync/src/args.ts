import { PosSyncError } from './safe-error.ts';
import type { RunMode } from './types.ts';

export function parseMode(argv: readonly string[]): RunMode {
  let mode: RunMode | undefined;
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (arg === undefined) {
      throw new PosSyncError('unknownArgument');
    }
    if (arg === '--') {
      continue;
    }
    if (arg === '--mode') {
      if (mode !== undefined) {
        throw new PosSyncError('unknownArgument');
      }
      mode = parseModeValue(argv[index + 1]);
      index += 1;
      continue;
    }
    if (arg.startsWith('--mode=')) {
      if (mode !== undefined) {
        throw new PosSyncError('unknownArgument');
      }
      mode = parseModeValue(arg.slice('--mode='.length));
      continue;
    }
    throw new PosSyncError('unknownArgument');
  }
  return mode ?? 'recent';
}

function parseModeValue(value: string | undefined): RunMode {
  if (
    value === 'recent' ||
    value === 'window35' ||
    value === 'full' ||
    value === 'period' ||
    value === 'period-full'
  ) {
    return value;
  }
  throw new PosSyncError('unknownMode');
}
