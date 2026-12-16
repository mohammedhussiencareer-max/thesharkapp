import { runDeductions } from '@/accounting/api';
import {
  accountingRunSubject,
  type AttemptReport,
  type RunHeld,
  type RunOutcome,
} from '@/accounting/run';
import { ConfirmedRefusalError, messageFrom } from '@/items/errors';
import { beginAction, hasAction, settleAction } from '@/items/request-id';
import { isDefiniteRefusal } from '@/lib/write-outcome';

/**
 * Starts the accounting processing that the sales page already has, after an
 * update. It uses the same held action as the page's "شغّل الخصم" button, so
 * a run that is in flight or waiting for its retry is never doubled, and an
 * unknown outcome stays on the page for the owner to retry there. A failure
 * here never throws: it does not change the message about the update.
 */
export async function runAccountingAfterUpdate(): Promise<void> {
  if (hasAction(accountingRunSubject)) return;
  const action = beginAction<RunHeld>(accountingRunSubject, (requestId) => ({
    requestId,
    report: null,
  }));
  try {
    let outcome: RunOutcome;
    try {
      outcome = await runDeductions((report: AttemptReport) => {
        action.report = report;
      });
    } catch (error) {
      settleAction(accountingRunSubject, action.requestId, error);
      return;
    }
    if (
      outcome.stop === 'call_failed' &&
      outcome.report === 'not_needed' &&
      isDefiniteRefusal(outcome.cause)
    ) {
      settleAction(
        accountingRunSubject,
        action.requestId,
        new ConfirmedRefusalError(messageFrom(outcome.cause)),
      );
      return;
    }
    if (
      outcome.stop === 'call_failed' &&
      (outcome.report === 'unreported' || outcome.report === 'busy')
    ) {
      settleAction(accountingRunSubject, action.requestId, outcome.cause);
      return;
    }
    settleAction(accountingRunSubject, action.requestId);
  } catch {
    // Nothing here may reach the update message.
  }
}
