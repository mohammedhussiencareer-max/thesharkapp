import { execFile } from 'node:child_process';
import { loadAccessToken } from './access-token.ts';
import { PosSyncError } from './safe-error.ts';

export type FindGcloud = (platform: NodeJS.Platform) => Promise<boolean>;

// `where` and `which` only look for the program; they start nothing of gcloud.
function findGcloud(platform: NodeJS.Platform): Promise<boolean> {
  return new Promise((resolve) => {
    execFile(
      platform === 'win32' ? 'where' : 'which',
      ['gcloud'],
      { windowsHide: true, shell: false, timeout: 10_000 },
      (error) => {
        resolve(error === null);
      },
    );
  });
}

// The Google access token of the PC. Says apart "gcloud is not installed"
// (`gcloudMissing`) from "gcloud has no usable login" (`googleTokenUnavailable`).
// A token in the environment of the program is never used here.
export async function loadDesktopToken(
  input: {
    env?: NodeJS.ProcessEnv;
    platform?: NodeJS.Platform;
    find?: FindGcloud;
    load?: typeof loadAccessToken;
  } = {},
): Promise<string> {
  const platform = input.platform ?? process.platform;
  const env: NodeJS.ProcessEnv = { ...(input.env ?? process.env) };
  delete env.POS_ACCESS_TOKEN;
  const find = input.find ?? findGcloud;
  if (!(await find(platform))) {
    throw new PosSyncError('gcloudMissing');
  }
  return (input.load ?? loadAccessToken)(env, undefined, platform);
}
