/**
 * 사용자에게 가는 인앱·푸시 알림 문구 — 수신자의 프로필 언어(User.language)로 고른다.
 * 제목만 쓴다(2026-10-11 결정). 관리자용 알림은 영어 고정이라 여기 없다.
 * 앱의 i18n 카탈로그(apps/mobile/src/i18n)와 별개 — 서버는 OS 푸시 본문을 만들어야 하므로 자체 사본을 둔다.
 */
export type UserNoticeKind =
  | 'QUOTE_SENT'
  | 'PAYMENT_PAID'
  | 'WORK_STARTED'
  | 'WORK_COMPLETED'
  | 'PAYMENT_REFUNDED'
  | 'REQUEST_REJECTED'
  | 'COMPLETION_NOTICE';

const FALLBACK = 'en';

const TITLES: Record<UserNoticeKind, Record<string, string>> = {
  QUOTE_SENT: {
    ko: '견적이 도착했어요',
    en: 'Your quote is ready',
    ja: 'お見積りが届きました',
    zh: '您的报价已准备好',
    de: 'Ihr Angebot ist da',
    es: 'Tu presupuesto está listo',
  },
  PAYMENT_PAID: {
    ko: '결제가 확인됐어요',
    en: 'Payment received',
    ja: 'お支払いを確認しました',
    zh: '已收到付款',
    de: 'Zahlung eingegangen',
    es: 'Pago recibido',
  },
  WORK_STARTED: {
    ko: '작업을 시작했어요',
    en: 'Work has started',
    ja: '作業を開始しました',
    zh: '已开始处理',
    de: 'Die Bearbeitung hat begonnen',
    es: 'Hemos empezado a trabajar',
  },
  WORK_COMPLETED: {
    ko: '요청이 완료됐어요',
    en: 'Your request is complete',
    ja: 'ご依頼が完了しました',
    zh: '您的请求已完成',
    de: 'Ihre Anfrage ist abgeschlossen',
    es: 'Tu solicitud está completa',
  },
  PAYMENT_REFUNDED: {
    ko: '환불이 처리됐어요',
    en: 'Your payment has been refunded',
    ja: '返金が完了しました',
    zh: '您的付款已退款',
    de: 'Ihre Zahlung wurde erstattet',
    es: 'Tu pago ha sido reembolsado',
  },
  // 본문에 관리자가 적은 사유가 그대로 들어간다 (유일하게 body를 쓰는 사용자 알림).
  // 고객 문구는 "거절"이 아니라 "취소" 톤 — 기획 결정 2026-10-21 (내부 상태명 REJECTED는 유지)
  REQUEST_REJECTED: {
    ko: '요청이 취소됐어요',
    en: 'Your request was cancelled',
    ja: 'ご依頼はキャンセルされました',
    zh: '您的请求已取消',
    de: 'Ihre Anfrage wurde storniert',
    es: 'Tu solicitud fue cancelada',
  },
  // 관리자의 완료 통지 — 고객은 앱 상세에서 기한 안에 확인하거나 이의를 제기한다 (약관 제6조)
  COMPLETION_NOTICE: {
    ko: '서비스가 완료됐어요 — 확인해 주세요',
    en: 'Your service is complete — please confirm',
    ja: 'サービスが完了しました — ご確認ください',
    zh: '服务已完成 — 请确认',
    de: 'Ihr Service ist abgeschlossen — bitte bestätigen',
    es: 'Tu servicio está completo — por favor confirma',
  },
};

/** 언어가 없거나 목록에 없으면 영어 */
export function userNoticeTitle(
  kind: UserNoticeKind,
  language: string | null | undefined,
): string {
  const titles = TITLES[kind];
  return (language && titles[language]) || titles[FALLBACK];
}

/** 견적 도착 메일 본문 — 견적 내용은 싣지 않고 앱으로 안내만 한다 (수신 주소가 검증되지 않은 연락수단일 수 있다) */
const QUOTE_EMAIL_BODY: Record<string, string> = {
  ko: 'LUNOTE 앱에서 견적을 확인해 주세요.',
  en: 'Open the LUNOTE app to view your quote.',
  ja: 'LUNOTEアプリでお見積りをご確認ください。',
  zh: '请打开 LUNOTE 应用查看您的报价。',
  de: 'Öffnen Sie die LUNOTE-App, um Ihr Angebot anzusehen.',
  es: 'Abre la app de LUNOTE para ver tu presupuesto.',
};

/** 언어가 없거나 목록에 없으면 영어 */
export function quoteEmailBody(language: string | null | undefined): string {
  return (language && QUOTE_EMAIL_BODY[language]) || QUOTE_EMAIL_BODY[FALLBACK];
}
