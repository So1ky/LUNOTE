# API 앞단 Caddy — route53 플러그인 포함(인증서를 DNS-01로 발급: ARCHITECTURE §12 'EKS → ECS 전환').
# 설정(Caddyfile)을 이미지에 넣는다 — admin API를 꺼 두므로 설정 변경은 새 이미지 배포로만 한다.
FROM caddy:2.11.9-builder AS build
RUN xcaddy build --with github.com/caddy-dns/route53@v1.6.3

FROM caddy:2.11.9-alpine
COPY --from=build /usr/bin/caddy /usr/bin/caddy
COPY Caddyfile /etc/caddy/Caddyfile
# 잘못된 설정이 이미지로 나가지 않게 빌드에서 검증한다(admin API가 꺼져 있어 배포 후에는 고칠 수 없다)
RUN AWS_REGION=ap-northeast-2 caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
