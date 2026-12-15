import { INestApplication, ValidationPipe } from '@nestjs/common';
import { Test, TestingModule } from '@nestjs/testing';
import { AuthProvider } from '@prisma/client';
import request from 'supertest';
import { App } from 'supertest/types';
import { AppModule } from './../src/app.module';
import { AppleTokenVerifier } from './../src/auth/social/apple-token.verifier';
import { GoogleTokenVerifier } from './../src/auth/social/google-token.verifier';
import { PrismaService } from './../src/prisma/prisma.service';
import {
  fakeAppleVerifier,
  fakeGoogleVerifier,
  fakeToken,
} from './support/fake-social';

describe('Social login (e2e)', () => {
  let app: INestApplication<App>;
  let prisma: PrismaService;
  const stamp = Date.now();

  // 헬퍼는 신규 가입 케이스가 섞여 있어 약관 동의를 기본으로 보낸다 — 미동의 케이스는 raw 호출로 검증
  const google = (idToken: string) =>
    request(app.getHttpServer())
      .post('/auth/google')
      .send({ idToken, termsAccepted: true });
  const apple = (body: Record<string, string>) =>
    request(app.getHttpServer())
      .post('/auth/apple')
      .send({ ...body, termsAccepted: true });
  const me = (accessToken: string) =>
    request(app.getHttpServer())
      .get('/auth/me')
      .set('Authorization', `Bearer ${accessToken}`)
      .expect(200);

  beforeAll(async () => {
    const moduleFixture: TestingModule = await Test.createTestingModule({
      imports: [AppModule],
    })
      .overrideProvider(GoogleTokenVerifier)
      .useValue(fakeGoogleVerifier)
      .overrideProvider(AppleTokenVerifier)
      .useValue(fakeAppleVerifier)
      .compile();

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
  });

  afterAll(async () => {
    await app.close();
  });

  it('Google 신규 → 200, 이메일 인증 완료·비밀번호 없음으로 생성', async () => {
    const sub = `g-new-${stamp}`;
    const res = await google(fakeToken(sub, `${sub}@gmail.test`)).expect(200);
    expect(res.body).toEqual({
      accessToken: expect.any(String) as string,
      refreshToken: expect.any(String) as string,
    });
    const user = await prisma.user.findFirstOrThrow({
      where: { provider: AuthProvider.GOOGLE, providerId: sub },
    });
    expect(user.emailVerifiedAt).not.toBeNull();
    expect(user.passwordHash).toBeNull();
    expect(user.termsAcceptedAt).toBeInstanceOf(Date);
  });

  it('Google 신규인데 약관 동의가 없으면 400, 사용자 미생성', async () => {
    const sub = `g-noterms-${stamp}`;
    await request(app.getHttpServer())
      .post('/auth/google')
      .send({ idToken: fakeToken(sub, `${sub}@gmail.test`) })
      .expect(400);
    const count = await prisma.user.count({
      where: { provider: AuthProvider.GOOGLE, providerId: sub },
    });
    expect(count).toBe(0);
  });

  it('Apple 신규인데 약관 동의가 없으면 400 (Google과 같은 경로)', async () => {
    const sub = `a-noterms-${stamp}`;
    await request(app.getHttpServer())
      .post('/auth/apple')
      .send({
        identityToken: fakeToken(sub, `${sub}@privaterelay.appleid.com`),
      })
      .expect(400);
  });

  it('기존 Google 사용자는 약관 동의 없이도 로그인된다', async () => {
    const sub = `g-new-${stamp}`;
    await request(app.getHttpServer())
      .post('/auth/google')
      .send({ idToken: fakeToken(sub, `${sub}@gmail.test`) })
      .expect(200);
  });

  it('같은 Google 계정 재로그인 → 같은 사용자, /auth/me에 provider', async () => {
    const sub = `g-again-${stamp}`;
    const first = await google(fakeToken(sub, `${sub}@gmail.test`)).expect(200);
    const second = await google(fakeToken(sub, `${sub}@gmail.test`)).expect(
      200,
    );
    const me1 = (await me((first.body as { accessToken: string }).accessToken))
      .body as { id: string };
    const me2 = (await me((second.body as { accessToken: string }).accessToken))
      .body as { id: string; provider: string };
    expect(me2.id).toBe(me1.id);
    expect(me2.provider).toBe('GOOGLE');
  });

  it('이메일 가입자와 같은 이메일 → 409 + 기존 provider', async () => {
    const email = `dup-${stamp}@test.lunote.app`;
    await request(app.getHttpServer())
      .post('/auth/signup')
      .send({ email, password: 'test-password-123', termsAccepted: true })
      .expect(201);
    const res = await google(fakeToken(`g-dup-${stamp}`, email)).expect(409);
    expect(res.body).toMatchObject({
      code: 'EMAIL_REGISTERED',
      provider: 'EMAIL',
    });
  });

  it('검증 실패 토큰 → 400', async () => {
    await google('bad-token').expect(400);
  });

  it('Apple 최초 로그인은 본문 이름 저장, 재로그인 이름은 덮어쓰지 않음', async () => {
    const sub = `a-name-${stamp}`;
    await apple({
      identityToken: fakeToken(sub, `${sub}@privaterelay.appleid.com`),
      firstName: 'Mina',
      lastName: 'Kim',
    }).expect(200);
    await apple({
      identityToken: fakeToken(sub, `${sub}@privaterelay.appleid.com`),
      firstName: 'Other',
    }).expect(200);
    const user = await prisma.user.findFirstOrThrow({
      where: { provider: AuthProvider.APPLE, providerId: sub },
    });
    expect(user).toMatchObject({ firstName: 'Mina', lastName: 'Kim' });
  });

  it('Apple 재로그인 토큰에 이메일이 없어도 기존 사용자는 로그인', async () => {
    const sub = `a-noemail-${stamp}`;
    await apple({
      identityToken: fakeToken(sub, `${sub}@privaterelay.appleid.com`),
    }).expect(200);
    await apple({ identityToken: fakeToken(sub) }).expect(200);
  });

  it('신규인데 이메일이 없으면 400', async () => {
    await apple({ identityToken: fakeToken(`a-none-${stamp}`) }).expect(400);
  });

  it('같은 계정 동시 가입 → 둘 다 200, 사용자 1명', async () => {
    const sub = `g-race-${stamp}`;
    const [a, b] = await Promise.all([
      google(fakeToken(sub, `${sub}@gmail.test`)),
      google(fakeToken(sub, `${sub}@gmail.test`)),
    ]);
    expect([a.status, b.status]).toEqual([200, 200]);

    // 위 두 요청은 타이밍에 따라 아래 경로를 지나기도 하고 안 지나기도 한다(CI에서 간헐 실패했다). 순서를 고정해 한 번 더 본다:
    // 늦은 요청의 첫 조회가 앞선 요청의 커밋보다 먼저 실행돼 "없음"을 본 뒤, 이메일 중복 확인에서 방금 생긴 자기 계정을 만난다.
    // (/auth/google은 분당 10회 제한이라 이 스위트에서 요청을 더 늘릴 수 없어 같은 테스트에 둔다)
    const spy = jest
      .spyOn(prisma.user, 'findFirst')
      .mockResolvedValueOnce(null);
    try {
      await google(fakeToken(sub, `${sub}@gmail.test`)).expect(200);
    } finally {
      spy.mockRestore();
    }

    expect(
      await prisma.user.count({
        where: { provider: AuthProvider.GOOGLE, providerId: sub },
      }),
    ).toBe(1);
  });
});
