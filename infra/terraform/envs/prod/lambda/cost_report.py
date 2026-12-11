"""전날(UTC 하루) AWS 비용을 Cost Explorer에서 읽어 디스코드로 보낸다.

매일 21:00 KST(12:00 UTC)에 EventBridge Scheduler가 호출한다. Cost Explorer의 하루는 UTC 기준이고
집계가 늦게 붙으므로(2026-12-12 실측: 마감 16시간 뒤 완료, 진행 중인 날은 14%만 잡힘) 마감 12시간 뒤에 조회한다.
"""

import json
import os
import urllib.request
from datetime import datetime, timedelta, timezone

import boto3

# Cost Explorer의 서비스 이름 중 뜻이 안 드러나는 것만 바꿔 표시한다.
SERVICE_LABELS = {"EC2 - Other": "EC2 기타(EBS·데이터 전송)"}


def daily_costs(ce, day):
    """day 하루의 서비스별 비용을 금액 내림차순으로 돌려준다."""
    costs = {}
    params = {
        "TimePeriod": {"Start": day.isoformat(), "End": (day + timedelta(days=1)).isoformat()},
        "Granularity": "DAILY",
        "Metrics": ["UnblendedCost"],
        "GroupBy": [{"Type": "DIMENSION", "Key": "SERVICE"}],
    }
    while True:
        page = ce.get_cost_and_usage(**params)
        for result in page["ResultsByTime"]:
            for group in result["Groups"]:
                amount = float(group["Metrics"]["UnblendedCost"]["Amount"])
                costs[group["Keys"][0]] = costs.get(group["Keys"][0], 0.0) + amount
        if "NextPageToken" not in page:
            break
        params["NextPageToken"] = page["NextPageToken"]
    return sorted(costs.items(), key=lambda item: item[1], reverse=True)


def month_total(ce, last_day):
    """last_day가 속한 달의 1일부터 last_day까지 합계."""
    page = ce.get_cost_and_usage(
        TimePeriod={
            "Start": last_day.replace(day=1).isoformat(),
            "End": (last_day + timedelta(days=1)).isoformat(),
        },
        Granularity="MONTHLY",
        Metrics=["UnblendedCost"],
    )
    return sum(float(r["Total"]["UnblendedCost"]["Amount"]) for r in page["ResultsByTime"])


def build_message(ce, day):
    costs = daily_costs(ce, day)
    next_day = day + timedelta(days=1)
    lines = [
        f"**AWS 비용 {day:%m/%d}** (KST {day:%m/%d} 09:00 ~ {next_day:%m/%d} 09:00)",
        f"합계 **${sum(amount for _, amount in costs):.2f}**",
    ]
    # 반올림해 $0.00이 되는 서비스는 뺀다.
    lines += [
        f"• {SERVICE_LABELS.get(service, service)} ${amount:.2f}" for service, amount in costs if amount >= 0.005
    ]
    # 보고 대상일이 말일이면 그 달 합계를 붙인다 — 세금·크레딧은 월초에 확정되므로 청구서와 조금 다를 수 있다.
    if next_day.day == 1:
        lines.append(f"{day.month}월 합계 **${month_total(ce, day):.2f}**")
    return "\n".join(lines)


def handler(event, context):
    # Cost Explorer API는 us-east-1 엔드포인트만 있다.
    ce = boto3.client("ce", region_name="us-east-1")
    yesterday = datetime.now(timezone.utc).date() - timedelta(days=1)
    message = build_message(ce, yesterday)

    secret = boto3.client("secretsmanager").get_secret_value(SecretId=os.environ["WEBHOOK_SECRET_ID"])
    webhook_url = json.loads(secret["SecretString"])["webhook-url"]
    request = urllib.request.Request(
        webhook_url,
        data=json.dumps({"content": message}).encode(),
        # 디스코드는 기본 Python-urllib User-Agent를 403으로 막는다.
        headers={"Content-Type": "application/json", "User-Agent": "lunote-cost-report"},
    )
    urllib.request.urlopen(request, timeout=10)
