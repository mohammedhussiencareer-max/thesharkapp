/** The ledger refuses a document dated more than 10 minutes ahead of its clock. */
export const futureTimeServerMessage = 'document time is in the future';

/** The ledger refuses to post while the server clock is behind its last posting. */
export const clockBehindServerMessage =
  'server clock is behind the last posting';

export const clockBehindMessage =
  'ساعة السيرفر متأخرة عن آخر حركة متسجلة — راجعوا الوقت على السيرفر وجرّبوا تاني';

export const futureTimeMessage = 'الوقت ده لسه ما جاش — راجع التاريخ والساعة';
