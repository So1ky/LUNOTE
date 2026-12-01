import { quoteEmailRecipient } from './notifications.processor';

describe('quoteEmailRecipient', () => {
  const account = 'account@example.com';

  it('연락수단이 email이고 형식이 유효하면 그 주소', () => {
    expect(quoteEmailRecipient('email: me@example.com', account)).toBe(
      'me@example.com',
    );
    expect(quoteEmailRecipient('Email:me@example.com ', account)).toBe(
      'me@example.com',
    );
  });

  it('다른 채널이거나 비어 있으면 계정 메일', () => {
    expect(quoteEmailRecipient('phone: +82 10-1234-5678', account)).toBe(
      account,
    );
    expect(quoteEmailRecipient('whatsapp: +1 555 123 4567', account)).toBe(
      account,
    );
    expect(quoteEmailRecipient('', account)).toBe(account);
  });

  it('email 채널이어도 형식이 틀리거나 여러 줄·여러 주소면 계정 메일', () => {
    expect(quoteEmailRecipient('email: not-an-email', account)).toBe(account);
    expect(quoteEmailRecipient('email: a@b.com, c@d.com', account)).toBe(
      account,
    );
    expect(
      quoteEmailRecipient('email: a@b.com\nBcc: victim@example.com', account),
    ).toBe(account);
  });
});
