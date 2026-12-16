# LUNOTE 아키텍처 (확정본)

> 최종 확정: 2026-07-21. 이 문서가 기술 의사결정의 단일 기준(Single Source of Truth)이다.
> 변경이 필요하면 이 문서를 먼저 수정하고 코드를 바꾼다.

## 1. 서비스 개요

한국 거주/입국 예정 외국인을 위한 컨시어지 플랫폼. 실결제가 발생하는 상용 서비스로,
1인이 개발·운영하므로 자동화(IaC, 배포 파이프라인)와 관측성을 통해 운영 부담을 최소화하는 것을
아키텍처의 제1원칙으로 한다.

**핵심 플로우**: 소셜 로그인 → 카테고리별 문의 등록(사진/파일 첨부) → 관리자 견적 발송 →
해외카드 결제(PortOne) → 상태 추적 (Reviewing → Paid → In Progress → Completed)

## 2. 확정 기술 스택

| 분류 | 선택 | 비고 |
|---|---|---|
| 모바일 앱 | React Native (Expo SDK 57) | iOS/Android 동시 출시. Expo Go 불가 — 개발 빌드 사용 |
| 관리자 웹 | **Vite + React SPA** (`apps/admin-web`) | 내부 운영 도구. 정적 빌드를 **Caddy 컨테이너**로 ECS 호스트에 띄우고 같은 태스크의 **Tailscale 컨테이너**(`admin.tail3e8320.ts.net`)로 tailnet에만 노출(§12). 기존 관리자 API(JWT + RolesGuard)만 소비, 백엔드 변경 없음 |
| 백엔드 | **NestJS (TypeScript)** | 프론트와 언어 통일, 1인 운영 속도 최우선 |
| ORM | **Prisma** | 타입 안전 쿼리 + 마이그레이션 관리 |
| DB | AWS RDS PostgreSQL, **Single-AZ** + PITR(5분) | 파일은 S3 (presigned URL). 2026-10-04 결정: 출시 후에도 Single-AZ 유지, **누적 실결제 10건 도달 시 Multi-AZ 전환**(속성 하나, 온라인 변경). 유실 위험은 PITR로 동일, 잃는 건 장애 시 자동 페일오버뿐 |
| 큐/캐시 | **Redis + BullMQ** | 푸시 알림 발송, 웹훅 재처리 잡 |
| 인증 | 이메일/비밀번호 + Google·Apple(네이티브 SDK ID 토큰을 서버가 jose로 검증) + JWT(Passport 가드) | 비밀번호는 argon2 해싱, 재설정은 이메일 링크 방식. 소셜 결정은 §11 소셜 로그인 |
| 결제 | PortOne (페이팔 SPB) + 수동 계좌이체 | 웹훅 서명 검증 + 멱등성 필수, 계좌이체는 관리자 확인 흐름 |
| 컨테이너 오케스트레이션 | **AWS ECS (EC2 방식, t4g.small 1대)** | 2026-12-15 EKS에서 전환(§12 'EKS → ECS 전환'). ALB·NAT 없이 Caddy가 TLS를 끝낸다 |
| CI/CD | **GitHub Actions**(OIDC로 AWS 인증, ECR push → 배포 Lambda가 마이그레이션 태스크 → ECS 서비스 갱신) | staging 자동, prod는 수동 실행 + environment 승인(§9). PR 검사 워크플로에는 배포 권한이 없다 |
| IaC | Terraform | 콘솔 수동 조작 금지 |
| 관측성 | **CloudWatch Logs·알람 + Sentry** | 알림은 SNS → 이메일 + 디스코드(§8). 트레이스는 끈다 |
| 시크릿 | AWS Secrets Manager | ECS 태스크 정의가 시크릿 키를 직접 참조한다. 읽는 권한은 환경별 실행 역할, 앱의 AWS 권한은 환경별 태스크 역할(§5) |

## 3. 시스템 아키텍처

```mermaid
graph TB
    subgraph Client
        APP[Expo RN 앱]
        ADMIN[관리자 웹<br/>tailnet 기기]
    end
    subgraph AWS
        R53[Route53<br/>A 레코드 → Elastic IP]
        subgraph VPC
            subgraph "Public Subnet (2a)"
                subgraph "ECS 호스트 (EC2 t4g.small 1대)"
                    CADDY[Caddy<br/>80·443, TLS]
                    API[api-prod<br/>NestJS + BullMQ 워커]
                    STG[api-staging<br/>+ Redis 컨테이너]
                    AW[admin-web<br/>+ Tailscale 컨테이너]
                end
            end
            subgraph "Private Subnet (2 AZ)"
                RDS[(RDS PostgreSQL<br/>Single-AZ + PITR)]
                REDIS[(ElastiCache Redis<br/>prod 전용)]
            end
        end
        S3[(S3: 첨부파일)]
        SM[Secrets Manager]
        CW[CloudWatch Logs·알람<br/>→ SNS → 이메일·디스코드]
    end
    PORTONE[PortOne PG]
    APP --> R53 --> CADDY
    CADDY --> API & STG
    ADMIN -- tailnet --> AW
    ADMIN -- 공개 API --> CADDY
    API --> RDS & REDIS & S3
    STG --> RDS & S3
    PORTONE -- webhook --> CADDY
    API -- 결제 조회/검증 --> PORTONE
    SM -. 태스크 정의가 키 참조 .-> API
    API -. 로그 .-> CW
```

- ECS 클러스터 `lunote`, EC2 방식 호스트 1대. 서비스 4개: `caddy`, `api-prod`, `api-staging`, `admin-web`.
  모든 태스크는 bridge 네트워크다(host 네트워크는 컨테이너에 인스턴스 메타데이터를 노출한다).
- Caddy가 TLS를 끝내고 호스트 포트로 넘긴다(prod 3000, staging 3001). 2초 간격으로 `/health`를 보고,
  배포로 태스크가 바뀌는 동안에는 요청을 붙잡아 둔다(`lb_try_duration`).
- BullMQ 워커는 API 프로세스에 통합돼 있다(§12).
- 구조를 고른 이유·감수한 것·되돌리는 기준은 §12 'EKS → ECS 전환'.

## 4. 네트워크 설계

- VPC 1개, 2개 AZ. **퍼블릭 서브넷에는 ECS 호스트 1대만**(2a, Elastic IP) 둔다. ALB와 NAT는 없다.
- `api.lunoteapp.com`·`api-staging.lunoteapp.com`은 Route53 A 레코드가 Elastic IP를 직접 가리킨다(TTL 60초).
  호스트 인바운드는 80·443만 연다. SSH는 열지 않고 SSM으로만 접속한다.
- TLS 인증서는 Caddy가 Let's Encrypt에서 DNS-01로 발급·갱신한다(route53 플러그인, 권한은 `_acme-challenge` TXT 변경만).
- RDS, Redis는 프라이빗 서브넷. 인터넷에서 직접 접근할 수 없고, 프라이빗 서브넷에는 아웃바운드 경로(NAT)가 없다.
- 보안그룹은 최소권한: `RDS SG ← lunote-app SG(5432)`, `Redis SG ← lunote-app SG(6379)`처럼
  SG 참조 방식으로만 연다(`lunote-app`은 ECS 호스트가 단다). CIDR 전체 개방 금지.
- 아웃바운드(PortOne 조회·메일·푸시·이미지 pull)는 호스트의 공인 IP로 바로 나간다. 나가는 IP = Elastic IP.
- **NAT는 기본으로 끈다(`enable_nat_gateway = false`)**. 프라이빗 서브넷에 컴퓨트를 다시 둘 때(§12 되돌리는 기준)
  켠다 — VPC 모듈에 fck-nat 인스턴스(t4g.nano)와 관리형 NAT Gateway 선택지가 남아 있다.
- S3 Gateway VPC 엔드포인트(무료)는 프라이빗 라우팅 테이블에 그대로 둔다.
- DB에 직접 붙어야 할 때만 `enable_bastion`으로 바스천 EC2를 띄워 SSM 포트포워딩을 쓴다(평소에는 없다).

## 5. 시크릿 관리

- 모든 시크릿(DB 비밀번호, PortOne API Secret, OAuth 클라이언트 시크릿, JWT 서명키)은
  **AWS Secrets Manager**에 저장하고 Terraform으로 리소스만 생성(값은 수동/CLI 주입).
- **ECS 태스크 정의가 시크릿의 JSON 키를 하나씩 참조**해 환경 변수로 넣는다(`envs/prod/ecs.tf`의 `ecs_api_secret_keys`).
  시크릿에 키를 추가하면 이 목록에도 추가해야 하고, 없는 키를 적으면 태스크가 뜨지 않는다. 값이 바뀌면 태스크를 다시 띄워야 반영된다.
- 시크릿을 읽는 주체는 **환경별 실행 역할**(`lunote-ecs-exec-api-{staging,prod}`)이라 staging에서 prod 시크릿을 읽을 수 없다.
  컨테이너의 AWS 권한은 **환경별 태스크 역할**로 부여한다. 호스트 인스턴스 역할에 권한을 몰아주지 않고,
  IMDSv2 + hop limit 1로 컨테이너가 인스턴스 역할을 받지 못하게 한다.
- **시크릿은 어떤 형태로든 git에 커밋하지 않는다.** `.env`는 로컬 개발 전용이며 `.gitignore` 대상.
  추가 방어선으로 `.githooks/pre-commit`이 시크릿 파일(.env/.pem/.key/.tfvars)과
  시크릿 패턴(AWS 액세스 키, 개인키 헤더, 긴 SECRET 값)을 커밋 단계에서 차단한다.
  로컬 `.env`는 권한 600으로 제한한다.
- **JWT는 암호화가 아니라 서명이다.** 페이로드는 base64로 누구나 읽을 수 있으므로
  사용자 ID와 role 외의 개인정보를 넣지 않는다. 서명키(JWT_SECRET)가 유출되면
  임의 사용자로 위장 가능하므로 프로덕션 값은 Secrets Manager에서만 관리하고
  환경별로 다른 값을 쓴다.

## 6. Terraform 상태 관리

- 원격 백엔드: **S3 버킷** (버저닝 + SSE 암호화 활성화), `use_lockfile = true`로 S3 네이티브 잠금 사용.
- 환경 분리는 디렉토리 방식: `infra/terraform/envs/prod` (필요시 `staging` 추가).
- 공용 모듈은 `infra/terraform/modules/` (vpc, ecs-host, rds, elasticache, s3, ecr).
- state 버킷과 잠금 설정 자체는 최초 1회 부트스트랩 스택으로 생성.

## 7. 결제 흐름과 웹훅 멱등성

```
사용자 결제 → PortOne → (1) 앱 콜백  (2) 서버 웹훅  ← 진실의 원천은 웹훅
```

- 앱 콜백은 UX용일 뿐, **결제 확정은 반드시 서버 웹훅 + PortOne 결제조회 API 교차검증**으로만 한다.
- 웹훅 처리 규칙:
  1. 서명(시그니처) 검증 실패 시 즉시 401 거부.
  2. `payment_events` 테이블에 PortOne 이벤트 ID를 **UNIQUE 제약**으로 저장 —
     중복 웹훅은 INSERT 충돌로 감지하고 200으로 무시 (멱등성).
  3. 결제 상태 전이는 DB 트랜잭션 안에서: 이벤트 기록 → PortOne API로 금액/통화 재검증 →
     주문 상태 변경 → 커밋. 금액 불일치 시 상태 변경 없이 알림만 발송.
  4. 처리 실패 시 5xx를 반환해 PortOne 재전송을 유도하고, BullMQ로 자체 재처리 잡도 등록.
- 주문 상태 머신: `REVIEWING → QUOTED → [PAYMENT_RECEIVED →] PAID → IN_PROGRESS → AWAITING_CONFIRMATION → COMPLETED`
  (+ `CANCELLED`, `REJECTED`, `REFUNDED`). 허용되지 않은 전이는 서비스 레이어에서 거부.
  - **AWAITING_CONFIRMATION (2026-10-21 기획 결정, 약관 제6조)**: 관리자의 "완료"는 고객에게 완료 **통지**다
    (`PATCH status AWAITING_CONFIRMATION`, `completionNoticedAt`·`confirmationDeadlineAt = 통지 + 5영업일(토·일 제외)` 저장).
    COMPLETED는 고객 확인(`PATCH /quote-requests/:id/confirm-completion`) 또는
    기한 경과 자동 완료(BullMQ repeatable 1시간 스캔, 조건부 updateMany + 고객 알림)가 만들고, 관리자는
    **AWAITING_CONFIRMATION에서만 강제 완료**(`PATCH status COMPLETED`, 비상용·감사 로그)할 수 있다 — 통지 없이 IN_PROGRESS에서 바로는 불가. 고객 이의제기
    (`PATCH /quote-requests/:id/dispute { reason }`)는 IN_PROGRESS로 복귀 + `disputeReason` + 관리자 알림·메일 — 관리자가 다시 통지하면 새 기한.
    지연 잡이 아니라 주기 스캔인 이유: Redis(staging 비영속)가 유실돼도 DB가 원천이라 다음 주기에 복구된다.
    환불 웹훅은 이 상태도 REFUNDED로, 탈퇴는 차단, 사용자 취소 불가.
  - **PAYMENT_RECEIVED (2026-10-20 기획 결정)**: PayPal 전용 중간 상태. 웹훅+교차검증이 결제 행을 PAID로
    만들면 문의는 QUOTED→PAYMENT_RECEIVED까지만 가고, **관리자가 관리자 웹에서 확인(`PATCH status PAID`)해야 PAID**가 된다
    (계좌이체의 "입금 확인"과 같은 수동 단계를 PayPal에도 두기로 한 제품 결정). 사용자 알림 "결제가 확인됐어요"는 이 시점에.
    이 상태에서는 재결제·사용자 취소 불가, 탈퇴 차단, 환불 웹훅은 REFUNDED로 보낸다. 계좌이체는 입금 확인이 곧 수동 단계라 QUOTED→PAID 직행.
  - **REJECTED (2026-10-20)**: 관리자 거절. REVIEWING(견적 전)에서만 `POST /admin/quote-requests/:id/reject { reason }`(1~500자 필수).
    `QuoteRequest.rejectionReason`에 저장하고 사용자 인앱·푸시 알림 본문으로 전달(관리자 자유 입력이라 번역하지 않는다).
    사용자 취소(CANCELLED)와 구분하기 위해 별도 상태. 종결 상태 — 취소·결제 불가, 탈퇴 차단 아님.
- **PG 전략 (2026-09-07 확정, 2026-09-23 개정)**: 1차 출시는 **페이팔(PortOne V2, SPB 일반결제)과
  수동 계좌이체(법인계좌)** 두 가지. 페이팔은 심사 없이 즉시 개통되고 무형 서비스 업종 제한이 없기 때문.
  국내 카드(KG이니시스)는 가계약을 진행하지 않고 소멸시킨다(2026-09-23) —
  국내 카드 수요가 지표로 입증되면 재신청한다(가계약→카드사 심사 리드타임 2~3주).
  엑심베이(해외카드 직접·Apple Pay)는 매출 검증 후 검토.
  - 페이팔은 판매자·구매자가 모두 한국 계정이면 결제 불가 — **해외 결제수단 보유자(입국 전/직후) 전용**이다.
    한국 계좌를 보유한 정착 외국인은 계좌이체가 커버한다.
  - **수동 계좌이체 (2026-09-23 확정)**: KRW 견적은 INICIS 도입 전까지 BANK_TRANSFER로 라우팅.
    PG 파이프라인(웹훅+교차검증) 밖의 별도 흐름: `입금 대기 → 관리자 입금 확인 → PAID`,
    입금 기한은 견적 유효기간(7일)과 같고 자동 만료 잡은 두지 않는다(만료 후 입금 확인 허용). 주문번호 기반 입금코드를 입금자명에 입력하게 해 매칭한다
    (입금자명·금액 불일치는 관리자 확인으로 마감). 환불은 수동 이체,
    현금영수증은 소비자 요청 시 홈택스 수동 발급. 입금 확인 자동화(가상계좌)는 국내 PG 재신청 시점에.
    **구현(2026-10-11)**: 결제수단은 문의 때 고객이 선택(`QuoteRequest.paymentMethod`), 견적 통화는 서버가 결정(PAYPAL→USD, BANK_TRANSFER→KRW).
    `POST /payments`는 KRW면 PortOne 없이 계좌 정보(ConfigMap)·입금자명 `LUNOTE<요청번호>`·기한(견적 만료)을 응답.
    입금 확인은 관리자 웹 → `POST /admin/payments/:id/confirm-transfer`(멱등, 감사 로그) → PayPal 웹훅과 같은 `markPaid()`로 PAID
    (2026-10-20부터 `markPaid()`의 문의 전이 목표는 provider별: BANK_TRANSFER→PAID, PAYPAL→PAYMENT_RECEIVED).
    자동 만료 잡 없음(견적 7일이 기한), 만료 후 확인 허용. 환불 REFUNDED 전이 관리자 기능은 후속.
  - 페이팔은 KRW를 받지 못하므로 PayPal 견적은 USD, 계좌이체 견적은 KRW다(통화는 결제수단이 결정).
    `Payment.provider`(PAYPAL / BANK_TRANSFER, 추후 INICIS)는 견적 통화로 라우팅한다 (USD→PAYPAL, KRW→BANK_TRANSFER).
    앱은 provider에 따라 결제 UI 컴포넌트를 분기한다 (페이팔=`PaymentUI` 버튼 렌더링, 국내 PG=`Payment` 결제창).
  - PortOne `totalAmount`는 통화 최소 단위 정수(USD 센트)다. 변환은 서버 `payments/currency.ts` 한 곳에서만.
  - 결제 의도(`POST /payments`)는 `quoteId`만 받는다 — 금액/통화의 원천은 서버의 Quote.
    응답에는 storeId/channelKey(공개 식별자)만 나가고 API Secret·웹훅 시크릿은 서버 밖으로 나가지 않는다.
  - 앱 콜백 후 `POST /payments/:id/confirm`은 웹훅과 **같은 전이 함수**를 호출한다
    (앱 결과는 신뢰하지 않고 PortOne 조회 API로 재검증). 상태 조건을 `updateMany`의 where에 넣어
    웹훅·confirm이 동시에 와도 전이는 한 번만 일어난다.
  - 같은 견적에 PAID 결제가 2건 생기는 것은 DB 부분 유니크 인덱스(`payments_one_paid_per_quote`)가 막는다.
  - 취소/환불은 PortOne 콘솔에서 실행하고 `Transaction.Cancelled` 웹훅으로 REFUNDED를 반영한다
    (관리자 환불 API는 필요가 입증될 때 추가). **PayPal 판매자 사이트에서 직접 환불하면 안 된다** —
    PortOne이 PG 측 취소를 동기화하지 않아 웹훅이 오지 않고 우리 DB는 PAID로 남는다
    (2026-10-28 실측, PortOne 문서도 "PG사 직접 취소 시 상태 불일치" 경고). 그렇게 어긋난 건은
    바스천 + psql로 `markRefunded`와 같은 전이를 수동 적용한다. PAID뿐 아니라 PENDING 결제(금액·통화 불일치,
    PAID 웹훅 유실)도 같은 경로로 REFUNDED가 된다 — 불일치 기록(`failReason='MISMATCH: …'`)은
    감사용으로 남기고, "미해결 불일치" = PENDING + MISMATCH.
  - 결제 의도 재사용은 사유 없는 PENDING(`failReason` null)만 — PG에 이미 결제된 불일치 결제의
    paymentId를 다시 내주지 않는다.
  - PortOne 외부 호출은 `PortOneGateway` 한 클래스로만 나간다 — e2e는 이 클래스를 가짜로 바꿔
    실 API 없이 서명 검증·불일치·중복·환불 시나리오를 검증한다.
- **견적 정책 (2026-07-24 확정)**: 견적은 발행 후 **불변** — 수정 API를 두지 않는다
  (관리자 임의 변경으로 인한 분쟁 방지). `Quote.expiresAt = 발행 + 7일`,
  만료된 견적으로는 결제할 수 없다. 관리자 행위(견적 발행 등)는 감사 로그 테이블에 기록한다.
- **알림 전달 보장 (2026-07-24 확정)**: 인앱 알림 행 생성은 유발 이벤트와 **같은 DB
  트랜잭션**에서 수행한다(DB-first — Redis 장애와 무관하게 유실 불가).
  BullMQ 큐는 이메일 등 외부 부수효과 전용 (재시도 3회, 최종 실패 허용).

## 8. 관측성 (Observability)

- **로그**: CloudWatch Logs. 로그 그룹 `/lunote/ecs/{api-prod,api-staging,caddy,admin-web}`, 보관 30일(staging 7일).
  앱 로그는 `nestjs-pino` JSON(요청별 request-id, 민감 필드 redaction). 조회는 Logs Insights.
- **지표**: 별도 수집기를 두지 않는다. API 지표는 **요청 로그에 건 지표 필터**(네임스페이스 `Lunote/Api`)로 만들고,
  호스트·RDS는 CloudWatch 기본 지표를 쓴다. ALB가 없어 요청 수·지연의 원천은 pino 요청 로그뿐이다.
- **트레이스**: 끈다(`OTEL_TRACES_EXPORTER=none`). 계측 코드(`@opentelemetry/sdk-node`)는 남아 있어 수집기를 붙이면 다시 켤 수 있다.
- **오류 추적**: Sentry(`skipOpenTelemetrySetup: true`). 이벤트의 요청 정보는 **허용 목록(method·쿼리 뺀 URL)만** 보낸다(`beforeSend`)
  — SDK 기본값도 Authorization·쿠키·요청 본문을 싣기 때문(2026-10-08 실측). environment는 `SENTRY_ENVIRONMENT`(staging·prod).
- **알람(prod만, `envs/prod/ecs-alarms.tf`)**: 5xx 5분 5건 이상 · 3초 이상 걸린 요청 5분 5건 이상(`/health` 제외) · 결제 금액 불일치 1건 ·
  웹훅 실패 1건(웹훅 경로의 4xx·5xx + '알 수 없는 결제' 로그) · Caddy 인증서 오류 1건 · 바깥 상태 검사 실패(Route53 → Elastic IP의 `/health`) ·
  EC2 상태 검사 실패 · OS 멈춤 3분 지속 시 자동 재부팅 · RDS 여유 스토리지 2GiB 미만 · RDS 커넥션 80 초과 · 로그 수집량 시간당 30MB 초과.
  P95 알람은 두지 않는다 — 트래픽이 적어 백분위가 요청 몇 건에 좌우되므로 "느린 요청 건수"로 본다.
  Route53 상태 검사 지표는 us-east-1에만 생겨 그 알람과 SNS 토픽 하나는 us-east-1에 있다.
  staging은 스캐너·수동 호출로 오탐만 늘어 걸지 않는다.
- **알림 경로**: 알람 → SNS `lunote-alerts` → 이메일 + Lambda `lunote-alert-discord` → 디스코드. 전달기 Lambda의 오류도 알람(이메일)으로 온다.
- **일일 비용 알림 (2026-12-12)**: EventBridge Scheduler(매일 21:00 KST) → Lambda → Cost Explorer → 디스코드(비용 전용 채널).
  전날(UTC 하루 = KST 09:00~다음 날 09:00) 합계와 서비스·사용 유형별 비용, 보고 대상일이 말일이면 월 합계.
  집계 지연 때문에 마감 12시간 뒤에 조회한다. EC2는 비용 할당 태그 `Name`으로 역할별(ECS 호스트·바스천) 금액을 함께 표시한다.
  실패는 CloudWatch 알람 → 이메일.
- **없는 것**: 대시보드, 트레이스, 비즈니스 지표(결제 성공률 등) 시각화. 필요해지면 CloudWatch 대시보드나 Logs Insights 저장 쿼리부터 붙인다.
  ELK는 검토 후 기각(§12).

## 9. CI/CD 파이프라인

```
PR(develop·main 대상) → pr-checks.yml: 세 앱 lint·타입 검사 + api 단위 테스트 (시크릿·배포 권한 없음)
develop push(apps/api 변경) → deploy-api.yml
  → lint → test → e2e → 이미지 빌드 → Trivy 스캔 → ECR push (git SHA 40자)
  → 배포 Lambda lunote-deploy-staging 호출
      → 태스크 정의 새 리비전 등록(이미지 태그만 교체) → prisma migrate deploy 태스크(종료 코드 0 확인) → 서비스 갱신
prod 승격 = deploy-api.yml 수동 실행(SHA 입력) → environment `prod` 승인 → lunote-deploy-prod 호출(같은 순서)
롤백 = 이전 SHA로 다시 배포(`sh scripts/ecs-deploy.sh <env> <tag>` 또는 워크플로 재실행). 이미지는 다시 빌드하지 않는다.
```

- **CI는 "어느 태그를 올릴지"만 정한다**: CI 역할(`lunote-gha-staging` = develop 브랜치, `lunote-gha-prod` = environment `prod`)은
  OIDC로 받고, ECR push(staging만)와 배포 Lambda 호출만 할 수 있다. **태스크 정의를 등록하거나 태스크를 띄울 수 없다.**
  staging과 prod가 서버 한 대를 공유해서, 임의의 컨테이너 설정(특권·호스트 마운트)을 등록·실행할 수 있는 주체는 서버 전체 권한을
  갖기 때문이다. Lambda는 Terraform이 등록한 리비전을 원본으로 이미지 태그만 바꾼다. Lambda 역할은 환경별이고
  `iam:PassRole`은 자기 환경의 태스크·실행 역할로만 한다. Lambda 코드는 Terraform apply로만 바뀐다.
- **prod 승격은 staging에서 지금 돌고 있는 SHA만** 받는다. GitHub environment `prod`는 승인 필수·develop 브랜치만·관리자 우회 끔.
- **배포는 옛 태스크 중지 → 새 태스크 시작** 순서다(호스트 포트가 고정이라 겹쳐 띄울 수 없다). Caddy가 재시작 동안 요청을
  붙잡아 두므로 실패가 아니라 지연(최대 수십 초)으로 나타난다. 실패한 배포는 서킷 브레이커가 되돌린다.
- **마이그레이션**은 전용 태스크 정의 `lunote-api-<env>-migrate`로 서비스 갱신 전에 돌린다. 실패하면 서비스를 바꾸지 않는다.
- **태스크 정의 골격(환경 변수·시크릿 키·메모리)은 Terraform**(`envs/prod/ecs.tf`)이 갖는다. 골격을 바꾸면 Lambda의 원본 ARN도
  같은 apply로 바뀌고, 서비스에는 다음 배포 때 반영된다.
- **Caddy·관리자 웹은 CI가 없다**(빌드 빈도가 낮다). `scripts/caddy-release.sh`·`scripts/admin-web-release.sh`로 사람이 빌드·push하고
  `ecs.tf`의 태그를 바꿔 `terraform apply -target=module.ecs_host`로 배포한다.
- `apps/api/`가 바뀐 커밋만 이미지를 만든다. fork PR은 빌드하지 않는다(public 저장소).
- **PR 검사와 배포는 워크플로를 나눈다**: fork PR의 코드는 `pr-checks.yml`(`contents: read`만, 시크릿 없음)에서만 돈다.
  `pull_request_target`은 쓰지 않는다.
- Actions의 서드파티 액션은 태그가 아니라 **커밋 SHA로 고정**한다(태그는 변조될 수 있다 — 2026-03 trivy-action 사고).
- 이미지 태그는 git SHA 기반. `latest` 태그 사용 금지 (롤백 가능성 확보). ECR은 IMMUTABLE 태그다.
- **스캔한 이미지 = 올리는 이미지**: 한 번 빌드한 이미지를 tar로 저장해 Trivy가 그 tar를 스캔하고, push job은 같은 tar를 받아
  이미지 ID를 대조한 뒤 올린다(다시 빌드하지 않는다).
- 감수하는 것: 배포 권한이 GitHub에 있다 — 공개 저장소라 OIDC 신뢰 조건과 environment 승인이 울타리다.

## 10. 비용 전략

- **구조 (2026-12-15 전환)**: 컴퓨트는 EC2 `t4g.small` 1대, ALB·NAT·EKS 없음. 고정비는 호스트 + RDS(db.t4g.micro Single-AZ ≈$21) +
  ElastiCache(cache.t4g.micro ≈$16) + 공인 IPv4 1개 + EBS 30GiB + Secrets Manager·Route53·CloudWatch.
  **예상 월 ≈$96~100**(세전, 전환 설계 추정치 — 실측은 일일 비용 알림으로 확인해 이 줄을 갱신한다). 전환 전은 ≈$231.
- **정지 모드 (2026-12-16~)**: 실사용자가 생길 때까지 RDS·ElastiCache를 지우고 호스트를 정지해 월 ≈$12만 남긴다(§12 '정지 모드').
- 매출 발생 전 고정비이므로 일일 비용 알림(§8)과 월 청구서로 실측·기록한다.
- **이력**: 2026-10-04 EKS 구축(≈$190/월) → 10-06 관측성 스택(+≈$35) → 11월 청구 $273.31 →
  12-02 NAT Gateway를 fck-nat 인스턴스로(≈-$38) → 12-15 EKS·ALB·NAT 철거. 11월 청구에서 워크로드가 도는 Spot 노드는 $8.28인데
  그것을 돌리는 플랫폼(EKS $72 + 코어 노드 $39.89 + EBS $9.85)이 $122였다는 것이 전환의 근거다(§12).
- **RDS Single-AZ (2026-10-04)**: 누적 실결제 10건 도달 시 `multi_az = true` 복원(§12 가용성 방침, ≈+$20/월).
- **일일 비용 알림 (2026-12-12)**: Cost Explorer API 요청당 $0.01 × 하루 2회(말일분은 3회) ≈ $0.6/월. Lambda·Scheduler는 무료 구간.
- **로그 수집량**: CloudWatch Logs는 수집 GB당 과금이다. `/health` 요청 로그가 환경당 하루 ≈60MB라 수집량 알람(시간당 30MB)을 둔다.
- 전체 스택은 Terraform만으로 재현 가능해야 한다 — 리전 장애 등 최악의 상황에서 RDS 백업 + `terraform apply`로 복구하는 것이 DR 전략의 기본이다.

## 11. 보안 체크리스트

시크릿 관리(§5)는 보안의 일부일 뿐이다. 실결제 서비스로서 갖춰야 할 항목을 단계별로 관리한다.

### 애플리케이션

- [x] 비밀번호 argon2 해싱 (원문 미저장)
- [x] 로그인 실패 시 계정 존재 여부 비노출 (모두 401)
- [x] 가입 이메일 인증 (6자리 코드, 해시 저장, 15분 만료, 시도 5회 제한) — 미인증 시 문의/업로드 차단
- [x] 입력 검증: 전역 ValidationPipe (whitelist + forbidNonWhitelisted)
- [x] SQL 인젝션: Prisma 파라미터 바인딩 (raw 쿼리 사용 시 반드시 `$queryRaw` 태그드 템플릿)
- [x] JWT 페이로드에 개인정보 미포함 (§5)
- [x] rate limiting — 로그인/가입은 강하게, 전역은 완만하게
- [x] 보안 HTTP 헤더 (helmet), CORS 허용 출처 명시
- [x] **리소스 소유권 검증(IDOR 방지)** — 문의 API에 적용 완료 (타인 접근 404, e2e 검증). 견적/결제 API에도 동일 패턴 적용 예정
- [ ] 파일 업로드: S3 presigned URL, 용량/MIME 제한, 실행 가능 확장자 차단
      — 용량 제한은 presigned POST의 `content-length-range` 조건으로 서버가 강제한다
- [ ] 토큰 무효화 — **refresh token rotation으로 확정(2026-07-24)**: 액세스 30분 +
      리프레시 30일, 리프레시는 해시로 DB 저장·사용 시마다 회전·재사용 탐지 시 세션 전체 폐기
- [x] 관리자 API에 role 기반 가드 (RolesGuard) — admin 견적 API 적용, e2e 검증

### 결제 (§7과 연동)

- [x] 웹훅 서명 검증 + 이벤트ID UNIQUE 멱등성 (구현·e2e 검증 완료 — `payments.e2e-spec.ts`)
- [x] 결제 확정 전 PortOne 조회 API로 금액/통화 교차검증 (`PaymentsService.applyRemote`)
- [x] **카드 정보는 어떤 형태로도 저장하지 않는다** — PortOne이 처리 (PCI-DSS 범위 회피).
      Payment 행에는 금액·통화·상태·PortOne 거래번호만 있다
- [x] 금액 불일치 감지 시 상태 변경 없이 알림 발송 (관리자 인앱 알림 + Sentry)
- [ ] 프로덕션 웹훅 URL 등록 + PortOne 발신 IP(52.78.5.241) 허용 검토 (A4)

### 인프라 (A2~A4)

- [x] RDS 저장 시 암호화(KMS), S3 SSE + 퍼블릭 액세스 차단 — RDS는 aws/rds 관리형 키,
      첨부 S3(staging/prod 2개)는 SSE-S3 + 퍼블릭 전면 차단 (2026-09-29, `infra/terraform/modules/rds`, `s3`)
- [x] 전 구간 TLS, HSTS — Caddy가 Let's Encrypt 인증서로 TLS를 끝내고 80→443 리다이렉트(2026-12-15부터, 그 전은 ACM + ALB),
      API가 HSTS 헤더, RDS는 CA 검증, Redis는 TLS(prod ElastiCache)
- [x] RDS/Redis 프라이빗 서브넷, 보안그룹 SG 참조 최소권한 (§4) — RDS Single-AZ(db.t4g.micro, §12) +
      Redis 7.1(TLS+AUTH, cache.t4g.micro)까지 SG 참조 인그레스로 구축 완료. ECR(`lunote/api`)은
      IMMUTABLE 태그로 latest 금지 규칙을 레지스트리 단에서 강제 (2026-09-29, `infra/terraform/modules/{rds,elasticache,ecr}`)
- [x] 컨테이너: 비root·읽기 전용 루트·capabilities 제거, 환경별 태스크 역할, IMDS hop limit 1 (§12 격리).
      EKS 시절의 NetworkPolicy에 해당하는 컨테이너 간 네트워크 차단은 없다 — 한 호스트의 bridge 네트워크를 공유한다(감수)
- [x] 이미지 취약점 스캔 — CI가 Trivy(HIGH/CRITICAL, 수정본 있는 것만)로 차단, `npm audit`은 경고 (2026-10-05 Phase 4).
      한계: `apps/api` 변경이 있는 커밋만 스캔한다 — 배포된 이미지의 신규 CVE는 잡지 못한다(2026-10-06 proxy-addr 사례), 주기 스캔은 Phase 5-2 후보
- [ ] 감사 로그: 결제 상태 전이·관리자 행위 기록 (분쟁 대응 근거)

### 법적 요구사항 (출시 전 필수)

- [ ] **개인정보보호법(PIPA)**: 개인정보 처리방침 게시, 수집·이용 동의 절차,
      보유기간·파기 정책, 개인정보 암호화 저장
- [ ] 앱스토어 심사용 개인정보 처리방침 URL, 데이터 수집 항목 신고
- [x] **앱 내 계정 삭제 기능** (App Store 5.1.1 필수) — 2026-10-09 구현(이메일·Google·Apple 가입자, Apple revoke 포함, 2026-10-10 prod 17410af47317).
- [ ] 외국인 이용자 대상이므로 처리방침 영문 제공

### 계정 삭제·개인정보 보존 (2026-10-09 결정)

- **즉시 익명화 + 거래 기록 보존**: 탈퇴 시 User 행은 남기고 `deletedAt` 표시, 이메일은
  `deleted+{id}@deleted.lunoteapp.invalid`로 대체, 이름·국적·언어·비밀번호 해시·providerId·아바타·인증 코드는 null.
  리프레시 토큰·알림(사용자 본인 + 해당 문의를 가리키는 관리자 `REQUEST_CREATED` 알림 — 본문에 이메일 포함) 삭제.
  `PAYMENT_*` 관리자 알림은 환불 신호이고 개인정보가 없어 보존.
- **보존 범위 = 결제 행이 하나라도 있는 문의**(전자상거래법 시행령 §6 계약·결제 5년/분쟁 3년, 국세기본법 §85의3 5년):
  문의·견적·결제·결제 이벤트 유지, `contactMethod` 비움, 첨부 행 삭제. 결제 행이 없는 문의는 견적·첨부와 함께 삭제.
- **차단**: PAID·IN_PROGRESS 문의가 있으면 409(완료·환불 후 탈퇴). REVIEWING·QUOTED는 탈퇴 시 CANCELLED.
  취소를 먼저 실행해 행을 잠근 뒤 차단 조건을 검사한다 — 결제 확정과 경쟁해도 PAID 문의가 남은 채 탈퇴되지 않는다.
- **파일**: 커밋 후 BullMQ `account-cleanup`이 S3 `uploads/{userId}/` 전체를 삭제(버킷 버전 관리 없음 = 영구 삭제), 5회 재시도.
- **분리 보관(개인정보보호법 §21③)**: 접근 통제로 논리 분리 — 관리자 문의 API는 탈퇴 사용자 문의를 제외, 분쟁 대응 시에만 DB 직접 조회.
- **경로**: 앱 `DELETE /users/me`(비밀번호 재입력), 앱 없이 요청(Google Play 요건)은 이메일 → 관리자 `DELETE /admin/users/:id`(감사 로그).
- **잡 payload**: 알림 메일 잡에는 이메일을 싣지 않는다(발송 시 조회) — 완료 잡이 Redis에 남기 때문(개인정보보호법 §21 지체 없는 파기).
- **관리자 조회**: `POST /admin/users/lookup`(본문 `{ email }`) — 이메일을 URL에 싣지 않는다(요청 로그·트레이스에 남음).
- **운영**: 정리 잡이 실패하면 같은 jobId로 add해도 무시되므로 `job.retry()` 또는 삭제 후 재등록한다. 태스크 역할 권한 apply가 이미지 배포보다 먼저여야 한다.
- **시스템 밖 잔존**: PortOne/PayPal의 결제자 정보, 관리자 메일함의 신규 문의 메일 — 처리방침(6-2)에 고지.
- **TODO(2031-10)**: 보존기간 5년이 지난 거래 기록 파기 배치 — 첫 만료 전까지 구현.
- **소셜 가입자**: 앱 탈퇴는 제공자 재로그인으로 재인증(토큰 sub = providerId, 발급 5분 이내). Apple은 재인증 code를 교환해 즉시 revoke(토큰 미저장),
  관리자 대행 삭제는 사용자에게 "설정 → Apple로 로그인에서 연결 해제"를 안내한다.

### 동의 기록 (2026-10-11 결정)

- **가입 동의**: `User.termsAcceptedAt`. 이메일 가입은 `SignupDto.termsAccepted=true` 필수(체크박스), 소셜은 로그인/가입이
  한 엔드포인트라 앱이 항상 `termsAccepted: true`를 보내고 서버는 **신규 생성 시에만** 검사한다(버튼 아래 "계속하면 동의" 고지가 근거).
- **청약철회 제한 동의**: `Payment.withdrawalConsentAt`. 결제 화면이 견적 확인 → 동의 체크 → `POST /payments`(`withdrawalConsent=true` 필수)
  순서라 결제 시도 행 생성 시각 = 동의 시각. 전자상거래법 §17②5호(동의하에 개시된 용역)의 증빙이며 PayPal 분쟁 대응용.
  PENDING 시도를 재사용하면 최초 동의 시각이 유지된다.
- 약관 버전은 저장하지 않는다 — 시각을 lunoteapp.com 문서의 시행일과 대조한다. 문서 본문은 웹이 단일 원천이고 앱은 링크만 한다.

### 푸시 알림 (2026-10-11 결정)

- **Expo Push Service** 경유(`exp.host`, fetch, 의존성 없음). 대상은 사용자 인앱 알림과 동일(`QUOTE_SENT`·`PAYMENT_PAID`) —
  인앱 생성 함수가 돌려주는 제목·본문을 그대로 `USER_PUSH` 잡으로 넣는다(커밋 후, 기존 관리자 메일과 같은 fire-and-forget).
- **토큰 존재 = opt-in**: `PushToken`(토큰 UNIQUE, 사용자당 N기기). `PUT/DELETE /users/me/push-token`. 로그아웃·탈퇴·`DeviceNotRegistered`·**세션 전체 폐기**(비밀번호 변경·재설정, 리프레시 재사용 탐지 — 분실 기기 보호)에 삭제.
  같은 토큰이 다른 사용자로 오면 소유자를 옮긴다(기기 공유).
- **권한 시점**: 첫 문의 제출 직후 안내 화면(1회) → OS 팝업. 이미 허용된 기기는 로그인 때 조용히 upsert(단, 설정에서 끈 기기는 기기 플래그 `optedOut`으로 제외). 설정 화면 토글, 거절 상태면 OS 설정으로.
- 자격증명: iOS APNs 키·Android FCM V1은 EAS credentials. `EXPO_PUSH_ACCESS_TOKEN`(선택, 시크릿)은 Enhanced push security용.
- 범위 밖: 유형별 on/off, 뱃지, 영수증 폴링, 관리자 푸시.

### 견적 도착 메일 (2026-12-01 결정)

- 사용자 알림 중 **`QUOTE_SENT`만** 메일로도 보낸다. 제목·본문은 **영어 고정**(`[LUNOTE] Your quote is ready`) — 인앱·푸시와 달리 프로필 언어를 따르지 않는다(기획 결정). 앱을 안 열거나 푸시를 끈 사용자가 견적을 놓치지 않게 하기 위함 — 기획 요청.
- **수신 주소**: 문의의 연락수단이 `email: <주소>`이고 형식이 유효하면 그 주소, 아니면 가입 계정 메일. 연락수단 주소는 검증되지 않은 자유 입력이라
  **본문에 견적 금액·설명·문의 내용을 넣지 않는다**(앱에서 확인하라는 한 줄만).
- `USER_QUOTE_EMAIL` 잡은 커밋 후 등록(fire-and-forget, 재시도 3회 후 최종 실패 허용). payload는 `requestId`뿐 — 주소는 발송 시 조회한다(계정 삭제 절의 잡 payload 규칙).
  탈퇴한 사용자에게는 보내지 않는다.
- 범위 밖: 다른 알림 유형의 메일, 메일 다국어, 수신 거부 설정, HTML 메일.

### 소셜 로그인 (2026-10-09 결정)

- **방식**: 네이티브 SDK가 받은 ID 토큰을 `POST /auth/google`·`/auth/apple`로 보내고 서버가 jose로 JWKS 서명·iss·aud·exp 검증.
  Passport OAuth 리다이렉트는 쓰지 않는다 — 딥링크 토큰 전달 구간 제거, Google client secret 불필요.
- **이메일 충돌**: 다른 방식으로 가입된 이메일이면 409 + 기존 provider. 자동 연결 없음(Google 비-Gmail 계정의 email_verified 신뢰 함정).
- **Apple은 iOS만**: Android Apple 로그인은 웹 리다이렉트가 필요해 제외. App Store 4.8 의무는 iOS만.
- **nonce 미사용**: 클라이언트 생성 nonce는 토큰과 함께 탈취돼 효과가 없다. 보호는 TLS·aud·Apple 토큰 10분 만료·탈퇴 재인증 5분·요청 본문 비기록.
- **Apple 서버 간 알림** `POST /auth/apple/notifications`: consent-revoked → 전 세션 폐기, account-delete → 자동 탈퇴
  (PAID·IN_PROGRESS면 세션 폐기 + 관리자 인앱 알림 `APPLE_ACCOUNT_DELETED` 후 수동 정리), email-* → 로그만.
  알림 주소는 번들 ID당 1개라 prod만 수신한다.
- **설정**: 공개 식별자(`GOOGLE_WEB_CLIENT_ID`, `APPLE_TEAM_ID`, `APPLE_KEY_ID`)는 ConfigMap, `.p8`(`APPLE_PRIVATE_KEY`)만 Secrets Manager.
- **구현 완료 2026-10-10**: PR #195(API)·#196(앱)·#197(탈퇴·알림), prod 17410af47317. 가입 화면에도 소셜 버튼(사용자 결정). 실기기 실측: Apple 가입·재로그인·탈퇴·설정 목록에서 LUNOTE 해제 확인.

## 12. 확정된 식별자·환경 결정 (구 미결정 사항)

- **도메인 `lunoteapp.com` / 번들 식별자 `com.lunoteapp` 확정 (2026-09-22)** — iOS/Android 동일.
  App Store 최초 등록 후 변경 불가하므로 등록 시 이 값 사용.
  (`app.json` 적용 완료 2026-10-09 — 소셜 콘솔 등록이 번들 ID에 묶이므로 등록 전에 교체했다.)
- **환경 분리 (2026-09-17, 2026-12-15 개정)**: staging과 prod는 **같은 ECS 호스트 위의 별도 서비스**다
  (`api-staging` 호스트 포트 3001, `api-prod` 3000). 시크릿은 `lunote/staging/app`·`lunote/prod/app`이고
  태스크 역할·실행 역할·첨부 버킷도 환경별이다. 한 커널을 공유하는 데 따른 격리 장치는
  아래 'EKS → ECS 전환'의 격리 항목. (전환 전에는 EKS 클러스터 1개의 네임스페이스 분리였다.)
- **API 실행 구성**:
  - **워커는 API 프로세스에 통합 유지**(기존 구상은 별도 워커): 큐가 관리자 이메일·푸시 전용이고 규모 가정이 ~50 MAU라
    분리 이점이 작다. 큐 부하가 생기면 워커 진입점을 분리한다.
  - **대수**: prod·staging 각 1대. 오토스케일링은 없다(호스트 한 대, 호스트 포트 고정).
  - **컨테이너**: 비root(uid 1000)·읽기 전용 루트·capabilities drop ALL. 컨테이너 헬스체크는 포트가 열렸는지만 본다 —
    `/health`는 DB가 죽으면 503이라 그것으로 판정하면 DB 장애가 재시작 루프가 된다. 트래픽에서 빼는 판단은 Caddy가 `/health`로 한다.
  - **DB TLS**: node-postgres는 `sslmode=require`에서 인증서를 검증한다. RDS CA 번들을 이미지에 넣고
    `NODE_EXTRA_CA_CERTS`로 신뢰시킨다(검증을 끄지 않는다).
  - **Redis**: `REDIS_URL`의 스킴(rediss=TLS)·AUTH·경로(논리 DB)를 BullMQ 연결 옵션으로 변환.
  - **권한**: 태스크 역할 `lunote-api-{staging,prod}` — 자기 환경 첨부 버킷의 객체 Put/Get만.
  - **진입**: PortOne 웹훅 경로는 `/payments/portone/webhook`(발신 IP allowlist는 미적용 — 서명 검증 + 조회 교차검증으로 방어).
- **staging Redis 분리 (2026-10-06 결정)**: staging은 같은 태스크 안의 Redis 컨테이너(`redis:7.4-alpine`, 비영속)를 쓰고
  ElastiCache는 prod 전용(논리 DB `/0`)이다. 논리 DB 번호는 같은 비밀번호로 서로 접속할 수 있어 권한 경계가 아니었다.
  잃는 것: staging이 ElastiCache(TLS+AUTH) 접속 경로를 검증하지 않는다 — URL 변환은 단위 테스트가 본다.
- **rate limit 저장소 (2026-10-06 결정)**: 프로덕션은 카운터를 Redis에 둔다(`@nest-lab/throttler-storage-redis`) —
  프로세스마다 메모리에 세면 한도가 프로세스 수만큼 느슨해진다. Redis 장애 시에는 통과(fail-open)시키고 요청이 대기하지 않게
  오프라인 큐를 끈다. 로컬·테스트는 인메모리.
- **부하 테스트 (2026-10-08, EKS 시절 실측)**: 1 vCPU 노드 2대·API 4개 구성에서 172 RPS까지 정상, ≈218 RPS에서 P95 3.3s로 꺾였고
  첫 병목은 노드 CPU였다(RDS CPU 18%). **지금 구조(t4g.small 1대, API 1개)의 한계는 측정하지 않았다** — 이보다 낮다고 본다.
  재측정 시점: 실사용 피크가 눈에 띄게 생기거나 느린 요청 알람이 울릴 때. 절차는 `loadtest/README.md`.
- **관리자 웹 상시 배포 (2026-10-12 결정, 2026-12-15 ECS 이전)**: `apps/admin-web`의 정적 빌드를 Caddy 컨테이너(비root·8080·읽기 전용 루트)로
  ECS 호스트에 1대 띄우고, 같은 태스크의 Tailscale 컨테이너가 `https://admin.tail3e8320.ts.net`으로 tailnet에만 노출한다
  (Tailscale이 tailnet 인증서로 TLS를 끝낸다). 기기 태그는 **`tag:admin-web`**, grants `autogroup:member → tag:admin-web:443`으로
  기획자(초대 member)는 관리자 웹만 닿는다. Tailscale 인증은 전용 OAuth 클라이언트(`lunote/shared/tailscale-admin-web`, 범위 auth_keys).
  브라우저는 공개 `api.lunoteapp.com`을 직접 호출한다(`CORS_ORIGINS`에 ts.net 오리진 1개). 배포는 §9(수동 빌드 + `ecs.tf` 태그).
  기각: Caddy가 `/api`를 내부로 중계(클라이언트 IP 유실, 관리자 API가 공개인 사실은 그대로), S3/CloudFront 공개 호스팅(tailnet 뒤에 둘 수 없음).
  S3 CORS는 안 바꾼다(첨부는 `<a>`·`<img>`로만 열어 CORS 비적용).
- **가용성 방침 (2026-09-22 SPOF 검토, 2026-10-04·12-15 개정)**: RDS는 **Single-AZ로 운영하다
  누적 실결제 10건 도달 시 Multi-AZ 전환** (`envs/prod/rds.tf`의 `multi_az` 속성 — 온라인 변경).
  데이터 유실 위험은 PITR(5분)로 Single-AZ에서도 동일, Multi-AZ가 더해주는 건 1~2분 자동
  페일오버뿐이라 실사용자 발생 전까지 ≈$20/월을 아낀다. Redis 단일 노드 유지(인앱 알림 DB-first 설계로 완화됨).
  컴퓨트는 호스트 1대(2a)라 그 자체가 단일 장애점이다 — 아래 '감수하는 것'과 '되돌리는 기준'.
- **EKS 시절의 결정 기록**: EKS·Karpenter 구성, ArgoCD App of Apps·External Secrets, Jenkins CI와 deploy key 울타리,
  Prometheus·Grafana·Loki·Tempo 스택, Tailscale Operator 관리 UI, 코어 노드 크기·AZ 고정, 수면 모드 스크립트는
  2026-12-15 철거와 함께 이 문서에서 뺐다. 근거가 필요하면 git 이력의 이 문서(철거 PR #285 이전)를 본다.
- **EKS → ECS(EC2 한 대) 전환 (2026-12-15 결정)**: EKS는 학습 목적으로 골랐고 그 목적은 끝났다. 11월 청구 $273.31에서
  워크로드가 도는 Spot 노드는 $8.28인데 그것을 돌리는 플랫폼(EKS 요금 $72 + 코어 노드 $39.89 + EBS $9.85)이 $122다. 트래픽이
  거의 없으므로 **비용을 최우선으로 하고 AZ 분산을 포기한다**(사용자 결정). 전환 후 월 약 $96~100 예상(세전 추정치, 전환 전 ≈$231).
  - **목표 구조**: ECS 클러스터 `lunote`에 EC2 `t4g.small` 1대(퍼블릭 서브넷 2a, Elastic IP). 그 위에 태스크 4개 —
    `caddy`(80·443, Let's Encrypt), `api-prod`, `api-staging`(+ 비영속 Redis 컨테이너), `admin-web`(+ Tailscale 컨테이너, tailnet 전용).
    **ALB와 NAT를 없앤다** — Route53 A 레코드가 Elastic IP를 직접 가리키고, 호스트가 퍼블릭 서브넷에 있어 아웃바운드에 NAT가 필요 없다.
    RDS·ElastiCache는 프라이빗 서브넷에 그대로 두고 호스트에 기존 `lunote-app` SG를 붙인다(데이터 계층 규칙 불변).
  - **배포**: GitHub Actions가 OIDC로 역할을 받아 ECR push → `prisma migrate deploy` 태스크(종료 코드 0 확인) → 서비스 갱신.
    prod 배포 역할은 GitHub environment `prod`(승인 필수)에서만 받는다. 태스크 정의 골격은 Terraform, 이미지 태그만 CI가 새 리비전으로 등록.
    호스트 포트가 고정이라 새·옛 태스크를 겹쳐 띄울 수 없어 **옛 태스크 중지 → 새 태스크 시작** 순서다. Caddy가 재시작 동안
    요청을 붙잡아 두므로(`lb_try_duration`) 실패가 아니라 지연으로 나타난다. 실패한 배포는 서킷 브레이커가 되돌린다.
  - **배포 파이프라인 (2026-12-15)**: `.github/workflows/deploy-api.yml` → `scripts/ecs-deploy.sh`(로컬·CI 공용) → **배포 Lambda**
    `lunote-deploy-{staging,prod}`. CI 역할(`lunote-gha-staging` = develop 브랜치, `lunote-gha-prod` = environment `prod`)은 ECR push(staging만)와
    Lambda 호출만 할 수 있고 **태스크 정의를 등록하거나 태스크를 띄울 수 없다**. Lambda가 Terraform이 등록한 리비전을 원본으로
    이미지 태그만 바꿔 등록 → 마이그레이션 → 서비스 갱신을 한다. 이유: staging과 prod가 서버 한 대를 공유해서, 임의의 컨테이너 설정
    (특권·호스트 마운트)을 등록·실행할 수 있는 주체는 서버 전체 권한을 갖는다 — CI가 정할 수 있는 것을 "어느 태그를 올릴지"로 줄였다.
    Lambda 역할은 환경별이고 `iam:PassRole`을 자기 환경의 태스크·실행 역할로만 한다. Lambda 코드는 Terraform apply로만 바뀐다.
    ECR 태그는 **git SHA 40자**(Jenkins 시절 이미지는 12자). 마이그레이션은 전용 태스크 정의
    `lunote-api-<env>-migrate` — API 정의는 호스트 포트가 고정이라 서비스가 떠 있는 동안 같은 정의로 태스크를 더 띄울 수 없다.
    prod 승격은 staging에서 **지금 돌고 있는** SHA만 받는다. Terraform이 골격을 바꾸면 Lambda의 원본 ARN도 같은 apply로 바뀌고,
    서비스에는 다음 배포 때 반영된다. 기각: CI가 직접 태스크 정의 등록(위 이유), 배포마다 사람이 terraform apply(자동 배포 불가).
  - **인증서는 DNS-01로 발급**한다(Caddy route53 플러그인을 넣은 이미지, ECR `lunote/caddy`). HTTP-01은 DNS가 이미 새 호스트를
    가리켜야 발급돼 전환 순간 TLS 실패 구간이 생기고 가중치 전환도 쓸 수 없다. 권한은 caddy 태스크 역할에 `_acme-challenge` TXT 레코드 변경만.
  - **관측**: 로그는 CloudWatch Logs(보관 30일, staging 7일). 5xx·지연 알람은 pino 요청 로그의 지표 필터로 만든다(ALB 지표가 없다).
    결제 금액 불일치·웹훅 실패는 기존 로그 줄에 지표 필터. 호스트가 통째로 죽는 경우를 위해 Route53 상태 검사(`/health`)와 EC2 상태 검사 알람을 둔다.
    트레이스는 끈다(`OTEL_TRACES_EXPORTER=none`), 오류 추적은 Sentry 유지. 알림은 SNS `lunote-alerts` → 이메일 + Lambda 전달기 → 디스코드.
    ELK는 검토 후 기각 — Elasticsearch·Kibana용 4GB급 인스턴스(≈$30/월)가 절감액을 상쇄한다.
  - **알람(prod만, `envs/prod/ecs-alarms.tf`)**: 5xx 5분 5건 이상 · 3초 이상 걸린 요청 5분 5건 이상(`/health` 제외) · 결제 불일치 1건 ·
    웹훅 실패 1건(웹훅 경로의 4xx·5xx + '알 수 없는 결제' 로그) · Caddy 인증서 오류 1건 · 바깥 상태 검사 실패 · EC2 상태 검사 실패 ·
    RDS 여유 스토리지 2GiB 미만 · RDS 커넥션 80 초과 · 로그 수집량 시간당 30MB 초과 · OS 멈춤 3분 지속 시 자동 재부팅. P95 알람은 옮기지 않았다 — 트래픽이 적어 백분위가
    요청 몇 건에 좌우되므로 "느린 요청 건수"로 본다. 상태 검사는 이름이 아니라 Elastic IP를 직접 본다(DNS 전환 전에도 ECS 쪽을 본다).
    Route53 상태 검사 지표는 us-east-1에만 생겨 그 알람과 SNS 토픽 하나는 us-east-1에 있다. staging은 스캐너·수동 호출로 오탐만 늘어 걸지 않는다.
  - **격리**: prod와 staging이 한 호스트(한 커널)를 쓴다. 태스크 역할 분리, IMDSv2 + hop limit 1(컨테이너가 인스턴스 역할을 못 받음),
    읽기 전용 루트·비root(uid 1000)로 막는다. 인바운드는 80·443만, SSH 없이 SSM으로만 접속한다.
  - **감수하는 것**: ① 호스트 1대가 단일 장애점 — 복구될 때까지 API 전체가 멈춘다. ② 배포 때 요청이 최대 수십 초 지연된다.
    ③ 호스트 OS·Caddy 패치를 직접 책임진다(자동 보안 업데이트 + 주기적 AMI 교체). ④ API 호스트가 ALB 없이 인터넷에 직접 붙는다.
    ⑤ 배포 권한이 GitHub에 생긴다 — 공개 저장소라 OIDC 신뢰 조건과 environment 승인이 울타리다.
  - **기각**: Fargate 최소 구성 + ALB 유지(월 ≈$18 더 듦 — 무중단 배포·호스트 관리 없음과 맞바꾼 금액), ElastiCache를 호스트 Redis로
    (추가 ≈$16 절감이지만 호스트 장애 시 BullMQ 대기 작업 유실), Lambda(BullMQ 상주 워커·콜드 스타트).
  - **되돌리는 기준**: 실사용량이 생겨 배포 지연이나 단일 장애점의 손실이 월 ≈$18을 넘으면 ALB를 다시 붙이고 Fargate로 옮긴다
    (같은 ECS라 태스크 정의·배포 파이프라인은 그대로 쓴다).
  - **순서**: Terraform·이미지(트래픽 영향 없음) → 배포 파이프라인 → staging DNS 전환 → prod 기동·알람 → prod DNS 전환 →
    관리자 웹 이전 → EKS·Karpenter·Jenkins·ArgoCD·관측 스택·ALB·NAT 철거.
    **철거는 관찰 기간 없이 전환 당일(2026-12-15)에 시작했다**(사용자 결정). 계획은 3~7일 관찰이었으나 실사용자가 0명이라
    병행 요금(하루 약 $5)을 내며 기다릴 이유가 없고, ECS 쪽 문제는 ECS에서 고치면 된다고 판단했다. 감수한 것: 철거 뒤에는
    EKS로 되돌릴 수 없고, ECS에서 PortOne 조회 API로 나가는 호출은 실결제 없이 확인하지 못한 채 철거했다
    (첫 실결제 때 확인한다). **철거 완료 2026-12-16**: 전체 `terraform plan` 변경 없음, EKS·ALB·NAT 0개.
- **정지 모드 (2026-12-16 결정) — 지금 서비스는 내려가 있다**: 실사용자가 0명이라 약 한 달간 서버를 내려 비용을 줄인다
  (기획 요청, 사용자 결정 — DB에 지킬 데이터가 없으므로 최대한 줄인다). 스위치는 `envs/prod`의 변수 `paused` 하나다.
  - **내리는 것**: RDS는 최종 스냅샷(`rds_snapshot_name`)만 남기고 삭제, ElastiCache 삭제, ECS 호스트는 **인스턴스 정지**(삭제 아님),
    Route53 상태 검사와 "데이터 없음 = 장애"로 보는 알람 2개 삭제. 월 ≈$53 절감(추정), 남는 고정비 월 ≈$12
    (호스트 디스크·Elastic IP·시크릿·도메인 영역·알람·보관 용량). 랜딩 페이지(CloudFront)는 그대로 열린다.
  - **호스트를 지우지 않는 이유**: 루트 디스크에 Let's Encrypt 인증서와 Tailscale 기기 등록이 있다. 지우면 다시 켤 때 관리자 웹 이름이
    다시 꼬이고(2026-12-15 `admin-1` 사고) 공인 IP가 바뀐다. 추가 절감은 월 ≈$6뿐이다.
  - **감수하는 것**: 스토어에 공개된 앱은 로그인·가입이 안 된다. staging·관리자 웹도 함께 내려간다. RDS 자동 백업(5분 단위 복구 이력)은
    사라지고 스냅샷 하나만 남는다. 정지 중 `apps/api`를 develop에 머지하면 배포 워크플로가 실패로 끝난다(켠 뒤 다시 실행).
    **스냅샷 복원 경로는 켜는 날 처음 실행한다.**
  - **내리는 절차**: RDS 삭제 보호 때문에 apply가 두 번이다. ① `-var paused=false -var rds_deletion_protection=false`로 보호만 해제
    ② 기본값(`paused = true`)으로 apply.
  - **다시 켜는 절차**: `paused` 기본값을 `false`로 바꿔 apply — RDS가 스냅샷에서 복원되고 ElastiCache·Redis 시크릿 버전·상태 검사·알람이
    다시 만들어지며 호스트가 시작된다(약 30분). 호스트가 DB·Redis보다 먼저 켜져 API 태스크가 재시작을 반복하므로, 그게 싫으면
    `-target=module.rds -target=module.redis -target=aws_secretsmanager_secret_version.redis`로 먼저 apply한 뒤 전체 apply를 한다.
    `/health`가 `db`·`queue` up인지 확인하고, 아니면 RDS 주소가 `DATABASE_URL`과 같은지 →
    Redis 시크릿(`lunote/shared/redis`, 정지 중에도 마지막 값이 남아 있다)의 주소가 새 ElastiCache와 같은지 →
    태스크를 다시 띄웠는지(`aws ecs update-service --force-new-deployment`) 순으로 본다.
    RDS는 스냅샷의 엔진 버전으로 복원된다(복원 때는 `engine_version`을 넘기지 않는다 — `modules/rds` 주석).
    또 내릴 때는 `rds_snapshot_name`을 새 이름으로 바꾼다(같은 이름의 스냅샷은 만들 수 없다).
- **앱 최소 지원 OS**: Expo SDK 57(RN 0.86) 기준 iOS 15.1 이상. 출시 시 확정한다.

## 13. 로드맵

백엔드/인프라 트랙과 앱(Expo) 트랙을 병행한다. 앱은 백엔드 API 계약이 잡히는 대로
화면을 붙여나가며, 백엔드의 TypeScript 타입(DTO)을 공유해 재작업을 방지한다.

**트랙 A — 백엔드 & 인프라**

| Phase | 내용 | 완료 기준 |
|---|---|---|
| **A1. 백엔드 코어** | NestJS + Prisma + Docker Compose 로컬 환경. 인증, 문의/견적/주문 도메인, PortOne 웹훅(멱등성 포함) | 로컬에서 전체 플로우 E2E 동작 + 테스트 |
| **A2. 기반 인프라** | Terraform: state 부트스트랩 → VPC → RDS/Redis/S3/ECR → EKS + Karpenter | `terraform apply`만으로 전체 재현 |
| **A3. 배포 파이프라인** | 수동 배포로 검증 → Jenkins + ArgoCD 구축, External Secrets, ALB Ingress + 도메인/TLS | push→자동 배포 무중단 동작 |
| **A4. 운영 준비** | 관측성 스택 + 알림, 부하 테스트, PortOne 실연동 심사 | 알림 받고 대응 가능한 상태 |

**트랙 B — 앱 (Expo)** — A1 시작 직후부터 병행

| Phase | 내용 | 완료 기준 |
|---|---|---|
| **B1. 앱 뼈대** | Expo 프로젝트 셋업, 내비게이션 구조(Figma 기반), 디자인 토큰, 소셜 로그인 화면 | 로그인 → 홈 진입 동작 |
| **B2. 핵심 플로우** | 문의 등록(사진/파일 업로드), 견적 확인, PortOne 결제 화면, 상태 추적 | 로컬 백엔드 대상 전체 플로우 동작 |
| **B3. 관리자 & 마감** | 관리자 화면(문의 처리, 견적 발송, 대시보드), 푸시 알림, 다국어(i18n) | 실 API 대상 E2E 완료 |
| **B4. 출시** | EAS 프로덕션 빌드, 스토어 심사 대응 | App Store / Play Store 출시 |

이 표는 2026-07 계획 당시의 기록이다. A2·A3의 EKS·Jenkins·ArgoCD·ALB는 2026-12-15에 ECS·GitHub Actions·Caddy로 바뀌었다(§12).

순서 규칙: A1이 첫 삽 (앱이 붙을 API 계약이 먼저). 인프라(A2~A4)는 A1이 동작한 뒤.
B4(출시)는 A4(운영 준비) 완료가 선행 조건 — 알림/대응 체계 없이 실결제 서비스를 열지 않는다.
