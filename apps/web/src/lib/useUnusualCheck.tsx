import { useState, type ReactNode } from 'react';

/**
 * `allow` returns false the first time it sees a set of warnings. The save
 * passes after the owner ticks the box for exactly those warnings; different
 * warnings ask again. `about` names the numbers when two entries can give the
 * same text.
 */
export function useUnusualCheck(disabled: boolean): {
  allow: (messages: readonly string[], about?: string) => boolean;
  box: ReactNode;
} {
  const [messages, setMessages] = useState<readonly string[]>([]);
  const [shownAbout, setShownAbout] = useState('');
  const [agreed, setAgreed] = useState(false);

  function allow(next: readonly string[], about = ''): boolean {
    const same =
      about === shownAbout && next.join('\n') === messages.join('\n');
    if (!same) {
      setMessages(next);
      setShownAbout(about);
      setAgreed(false);
    }
    return next.length === 0 || (same && agreed);
  }

  const box =
    messages.length === 0 ? null : (
      <div
        role="alert"
        className="flex flex-col gap-2 rounded border border-amber-500 bg-amber-50 p-3"
      >
        <p className="font-semibold">أرقام بعيدة عن المعتاد، راجعها</p>
        <ul className="flex flex-col gap-1">
          {messages.map((message, index) => (
            <li key={`${index}:${message}`}>{message}</li>
          ))}
        </ul>
        <label className="flex items-center gap-2">
          <input
            type="checkbox"
            checked={agreed}
            disabled={disabled}
            onChange={(event) => setAgreed(event.target.checked)}
          />
          راجعت الأرقام وهي صح
        </label>
      </div>
    );
  return { allow, box };
}
