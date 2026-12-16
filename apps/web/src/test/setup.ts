import { cleanup } from '@testing-library/react';
import { afterEach } from 'vitest';
import '@testing-library/jest-dom/vitest';
import { resetSaveGuard } from '@/lib/save-guard';

afterEach(() => {
  cleanup();
  resetSaveGuard();
});
