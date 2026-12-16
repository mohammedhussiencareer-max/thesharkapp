import type { Readable, Writable } from 'node:stream';
import { MAX_INPUT_BYTES } from './desktop-protocol.ts';
import type { DesktopIo } from './desktop.ts';

// Reads the first line of `stdin` and keeps reading, so that the end of the
// stream is seen at any time. A first line longer than the limit counts as a
// line (the parser then refuses it). Later lines are ignored.
export function createStreamIo(stdin: Readable, stdout: Writable): DesktopIo {
  let resolveFirst: (line: string | null) => void = () => undefined;
  let resolveClosed: () => void = () => undefined;
  const firstLine = new Promise<string | null>((resolve) => {
    resolveFirst = resolve;
  });
  const closed = new Promise<void>((resolve) => {
    resolveClosed = resolve;
  });
  let buffer = '';
  let gotLine = false;

  stdin.setEncoding('utf8');
  stdin.on('data', (chunk: string) => {
    if (gotLine) {
      return;
    }
    buffer += chunk;
    const newline = buffer.indexOf('\n');
    if (newline >= 0) {
      gotLine = true;
      resolveFirst(buffer.slice(0, newline).replace(/\r$/, ''));
      buffer = '';
    } else if (Buffer.byteLength(buffer, 'utf8') > MAX_INPUT_BYTES) {
      gotLine = true;
      resolveFirst(buffer);
      buffer = '';
    }
  });
  const end = (): void => {
    if (!gotLine) {
      gotLine = true;
      // A last line without a newline is still a line.
      resolveFirst(buffer.length > 0 ? buffer.replace(/\r$/, '') : null);
      buffer = '';
    }
    resolveClosed();
  };
  stdin.on('end', end);
  stdin.on('close', end);
  stdin.on('error', end);

  return {
    firstLine,
    closed,
    write(line: string): Promise<void> {
      return new Promise((resolve, reject) => {
        stdout.write(`${line}\n`, (error) => {
          if (error) {
            reject(error);
          } else {
            resolve();
          }
        });
      });
    },
  };
}
