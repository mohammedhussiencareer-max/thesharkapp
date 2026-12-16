import type { SyncErrorCode, SyncProgress, SyncResult } from '@/sync/events';

export const updateButtonLabel = 'تحديث المبيعات';
export const updateRunningLabel = 'جاري تحديث المبيعات…';
export const desktopOnlyNotice =
  'تحديث المبيعات بيشتغل من برنامج سطح المكتب بس.';
export const startingText = 'بنبدأ التحديث…';

/** One short sentence for what the program is doing now. */
export function progressText(progress: SyncProgress | null): string {
  if (progress === null) return startingText;
  switch (progress.step) {
    case 'starting':
      return startingText;
    case 'reading':
      return 'بنقرا المبيعات من الكاشير…';
    case 'sending':
      return progress.pagesTotal > 0
        ? `بنحفظ المبيعات، صفحة ${String(Math.min(progress.pagesDone + 1, progress.pagesTotal))} من ${String(progress.pagesTotal)}…`
        : 'بنحفظ المبيعات…';
    case 'checking_missing':
      return 'بنراجع الطلبات اللي اتشالت من الكاشير…';
    case 'applying_scope':
      return 'بنثبّت نتيجة التحديث…';
    case 'finishing':
      return 'بننهي التحديث…';
    case 'done':
      return 'خلص التحديث.';
  }
}

export const completeText = 'المبيعات اتحدّثت.';
export const incompleteText =
  'التحديث اتحفظ بس مش كامل. التحديث الجاي هيحاول تاني. قبل تفعيل خصم المخزون ده طبيعي.';

export function resultText(result: SyncResult): string {
  return result.complete ? completeText : incompleteText;
}

/** What went wrong, and what to do about it. */
export const errorTexts: Record<SyncErrorCode, string> = {
  sync_running: 'فيه تحديث تاني شغال دلوقتي. استنى لما يخلص وجرّب تاني.',
  run_lost:
    'التحديث ده اتقطع لأن تحديث تاني خد مكانه. اضغط تحديث المبيعات تاني.',
  gcloud_missing:
    'برنامج gcloud مش متسطّب على الجهاز ده. سطّبه وسجّل دخول بحساب يقدر يقرا الكاشير، وبعدين جرّب تاني.',
  gcloud_login:
    'gcloud مفيهوش تسجيل دخول شغّال. سجّل دخول بحساب يقدر يقرا الكاشير (gcloud auth login --configuration=theshark)، وبعدين جرّب تاني.',
  pos_refused:
    'الكاشير رفض القراية. اتأكد إن حساب gcloud ليه صلاحية القراية، وبعدين جرّب تاني.',
  session_invalid:
    'جلسة الدخول خلصت أو مش صالحة. اطلع وادخل تاني، وبعدين اضغط تحديث المبيعات.',
  network: 'مفيش اتصال بالنت أو الاتصال ضعيف. اتأكد من النت وجرّب تاني.',
  other: 'حصل خطأ في التحديث. جرّب تاني، ولو اتكرر كلّم اللي بيدعم البرنامج.',
};

export const lastSyncPrefix = 'آخر مزامنة';
