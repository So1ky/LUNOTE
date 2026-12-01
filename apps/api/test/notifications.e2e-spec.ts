import { INestApplication, ValidationPipe } from '@nestjs/common';
import { Test, TestingModule } from '@nestjs/testing';
import { UserRole } from '@prisma/client';
import request from 'supertest';
import { App } from 'supertest/types';
import { AppModule } from './../src/app.module';
import { PrismaService } from './../src/prisma/prisma.service';

const MAILPIT_API = 'http://localhost:8025/api/v1';

describe('Notifications (e2e)', () => {
  let app: INestApplication<App>;
  let prisma: PrismaService;
  const stamp = Date.now();
  const password = 'test-password-123';
  const adminEmail = `noti-admin-${stamp}@test.lunote.app`;
  const userEmail = `noti-user-${stamp}@test.lunote.app`;
  // 문의에 적는 연락수단 메일 — 계정 메일과 다른 주소여야 수신 주소 규칙을 구분할 수 있다
  const contactEmail = `noti-contact-${stamp}@test.lunote.app`;
  let adminToken: string;
  let userToken: string;
  let requestId: number;

  const signup = async (email: string) => {
    const res = await request(app.getHttpServer())
      .post('/auth/signup')
      .send({ email, password, termsAccepted: true })
      .expect(201);
    const token = (res.body as { accessToken: string }).accessToken;
    await verifyByDb(email);
    return token;
  };
  const verifyByDb = async (email: string) => {
    // 게이트(EmailVerifiedGuard) 통과용 — 인증 플로우 자체는 email-verification 스펙에서 검증
    await prisma.user.update({
      where: { email },
      data: { emailVerifiedAt: new Date() },
    });
  };

  const login = async (email: string) => {
    const res = await request(app.getHttpServer())
      .post('/auth/login')
      .send({ email, password })
      .expect(200);
    return (res.body as { accessToken: string }).accessToken;
  };

  /** 조건이 참이 될 때까지 폴링 (워커가 비동기라서) */
  const waitFor = async <T>(fn: () => Promise<T | null>, ms = 10_000) => {
    const deadline = Date.now() + ms;
    while (Date.now() < deadline) {
      const result = await fn();
      if (result) return result;
      await new Promise((r) => setTimeout(r, 300));
    }
    return null;
  };

  beforeAll(async () => {
    const moduleFixture: TestingModule = await Test.createTestingModule({
      imports: [AppModule],
    }).compile();

    app = moduleFixture.createNestApplication();
    app.useGlobalPipes(
      new ValidationPipe({
        whitelist: true,
        forbidNonWhitelisted: true,
        transform: true,
      }),
    );
    await app.init();
    prisma = app.get(PrismaService);

    userToken = await signup(userEmail);
    await signup(adminEmail);
    await prisma.user.update({
      where: { email: adminEmail },
      data: { role: UserRole.ADMIN },
    });
    adminToken = await login(adminEmail);
  });

  afterAll(async () => {
    await app.close();
  });

  it('문의 등록 → 관리자 인앱 알림 + 이메일 수신', async () => {
    const created = await request(app.getHttpServer())
      .post('/quote-requests')
      .set('Authorization', `Bearer ${userToken}`)
      .send({
        category: 'BANK',
        description: 'Need help opening a bank account as a foreigner.',
        contactMethod: `email: ${contactEmail}`,
      })
      .expect(201);
    requestId = (created.body as { id: number }).id;

    // 인앱: 관리자 알림함에 나타날 때까지 폴링
    const inApp = await waitFor(async () => {
      const res = await request(app.getHttpServer())
        .get('/notifications')
        .set('Authorization', `Bearer ${adminToken}`);
      const body = res.body as {
        items: { requestId: number | null; type: string }[];
        unreadCount: number;
      };
      const hit = body.items.find(
        (n) => n.requestId === requestId && n.type === 'REQUEST_CREATED',
      );
      return hit ? body : null;
    });
    expect(inApp).not.toBeNull();
    expect(inApp!.unreadCount).toBeGreaterThanOrEqual(1);

    // 이메일: Mailpit API에서 수신 확인
    const mail = await waitFor(async () => {
      const res = await fetch(
        `${MAILPIT_API}/search?query=${encodeURIComponent(adminEmail)}`,
      );
      const data = (await res.json()) as {
        messages: { Subject: string }[];
      };
      return (
        data.messages.find((m) => m.Subject.includes(`#${requestId}`)) ?? null
      );
    });
    expect(mail).not.toBeNull();
  });

  /** Mailpit에서 이 주소를 수신자(To)로 하는 견적 도착 메일 — 검색은 본문도 매칭하므로 To로 거른다 */
  const quoteMailsTo = async (address: string) => {
    const res = await fetch(
      `${MAILPIT_API}/search?query=${encodeURIComponent(address)}`,
    );
    const data = (await res.json()) as {
      messages: {
        To: { Address: string }[] | null;
        Subject: string;
        Snippet: string;
      }[];
    };
    return data.messages.filter(
      (m) =>
        (m.To ?? []).some((t) => t.Address === address) &&
        m.Subject === '[LUNOTE] Your quote is ready',
    );
  };

  it('견적 발송 → 사용자 인앱 알림(프로필 언어) + 연락수단 메일로 견적 도착 메일(영어 고정)', async () => {
    // 수신자가 한국어를 쓰면 알림 제목도 한국어 (푸시는 이 문구의 복사본)
    await request(app.getHttpServer())
      .patch('/users/me')
      .set('Authorization', `Bearer ${userToken}`)
      .send({ language: 'ko' })
      .expect(200);

    await request(app.getHttpServer())
      .post(`/admin/quote-requests/${requestId}/quote`)
      .set('Authorization', `Bearer ${adminToken}`)
      .send({ amount: 120, explanation: 'Bank account opening support.' })
      .expect(201);

    const inApp = await waitFor(async () => {
      const res = await request(app.getHttpServer())
        .get('/notifications')
        .set('Authorization', `Bearer ${userToken}`);
      const body = res.body as {
        items: {
          id: string;
          requestId: number | null;
          type: string;
          title: string;
          body: string;
        }[];
      };
      return (
        body.items.find(
          (n) => n.requestId === requestId && n.type === 'QUOTE_SENT',
        ) ?? null
      );
    });
    expect(inApp).not.toBeNull();
    expect(inApp!.title).toBe('견적이 도착했어요');
    expect(inApp!.body).toBe('');

    // 메일: 연락수단이 email이면 거기 적은 주소로 간다 (ARCHITECTURE §11 견적 도착 메일)
    const mails = await waitFor(async () => {
      const hits = await quoteMailsTo(contactEmail);
      return hits.length > 0 ? hits : null;
    });
    expect(mails).toHaveLength(1);
    // 메일은 프로필 언어(ko)와 무관하게 영어 고정
    // 견적 내용(설명·금액)은 메일에 싣지 않는다 — 주소가 검증되지 않은 자유 입력이다
    expect(mails![0].Snippet).toContain(
      'Open the LUNOTE app to view your quote.',
    );
    expect(mails![0].Snippet).not.toContain('Bank account opening support');
    expect(mails![0].Snippet).not.toContain('120');
    // 계정 메일로는 가지 않는다
    expect(await quoteMailsTo(userEmail)).toHaveLength(0);
  });

  it('연락수단이 메일이 아니면 견적 도착 메일은 가입 계정 메일로 간다', async () => {
    const created = await request(app.getHttpServer())
      .post('/quote-requests')
      .set('Authorization', `Bearer ${userToken}`)
      .send({
        category: 'BANK',
        description: 'Need help opening a second bank account.',
        contactMethod: 'phone: +82 10-1234-5678',
      })
      .expect(201);
    const phoneRequestId = (created.body as { id: number }).id;

    await request(app.getHttpServer())
      .post(`/admin/quote-requests/${phoneRequestId}/quote`)
      .set('Authorization', `Bearer ${adminToken}`)
      .send({ amount: 90, explanation: 'Second account support.' })
      .expect(201);

    const mails = await waitFor(async () => {
      const hits = await quoteMailsTo(userEmail);
      return hits.length > 0 ? hits : null;
    });
    expect(mails).toHaveLength(1);
    // 앞 케이스의 연락수단 주소로 추가 발송되지 않았다
    expect(await quoteMailsTo(contactEmail)).toHaveLength(1);
  });

  it('읽음 처리 → unreadCount 감소, 타인 알림은 404', async () => {
    const list = await request(app.getHttpServer())
      .get('/notifications')
      .set('Authorization', `Bearer ${userToken}`)
      .expect(200);
    const body = list.body as {
      items: { id: string }[];
      unreadCount: number;
    };
    const target = body.items[0];

    // 타인(관리자)이 사용자의 알림을 읽음 처리 시도 → 404
    await request(app.getHttpServer())
      .patch(`/notifications/${target.id}/read`)
      .set('Authorization', `Bearer ${adminToken}`)
      .expect(404);

    // 본인은 성공
    await request(app.getHttpServer())
      .patch(`/notifications/${target.id}/read`)
      .set('Authorization', `Bearer ${userToken}`)
      .expect(200);

    const after = await request(app.getHttpServer())
      .get('/notifications')
      .set('Authorization', `Bearer ${userToken}`)
      .expect(200);
    expect((after.body as { unreadCount: number }).unreadCount).toBe(
      body.unreadCount - 1,
    );
  });
});
