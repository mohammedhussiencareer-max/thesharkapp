import { PassThrough } from 'node:stream';
import { describe, expect, it } from 'vitest';
import { createStreamIo } from './desktop-io.ts';
import { MAX_INPUT_BYTES } from './desktop-protocol.ts';

function pipes() {
  const stdin = new PassThrough();
  const stdout = new PassThrough();
  const chunks: string[] = [];
  stdout.on('data', (chunk: Buffer) => chunks.push(chunk.toString('utf8')));
  return { stdin, stdout, chunks, io: createStreamIo(stdin, stdout) };
}

describe('createStreamIo', () => {
  it('gives the first line, also when it comes in pieces, and stays open', async () => {
    const p = pipes();
    p.stdin.write('{"a":');
    p.stdin.write('1}\r\nsecond line\n');
    expect(await p.io.firstLine).toBe('{"a":1}');
    let closed = false;
    void p.io.closed.then(() => {
      closed = true;
    });
    await new Promise((resolve) => setTimeout(resolve, 20));
    expect(closed).toBe(false);
    p.stdin.end();
    await p.io.closed;
    expect(closed).toBe(true);
  });

  it('gives null when stdin closes before a line', async () => {
    const p = pipes();
    p.stdin.end();
    expect(await p.io.firstLine).toBeNull();
    await p.io.closed;
  });

  it('cuts a first line that is far too long', async () => {
    const p = pipes();
    p.stdin.write('x'.repeat(MAX_INPUT_BYTES + 10));
    const line = await p.io.firstLine;
    expect(line?.length).toBeGreaterThan(MAX_INPUT_BYTES);
  });

  it('writes one line for each call', async () => {
    const p = pipes();
    await p.io.write('{"type":"error","code":"other"}');
    expect(p.chunks.join('')).toBe('{"type":"error","code":"other"}\n');
  });
});
