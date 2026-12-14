"""전날(UTC 하루) AWS 비용을 Cost Explorer에서 읽어 디스코드로 보낸다.

매일 21:00 KST(12:00 UTC)에 EventBridge Scheduler가 호출한다. Cost Explorer의 하루는 UTC 기준이고
집계가 늦게 붙으므로(2026-12-12 실측: 마감 16시간 뒤 완료, 진행 중인 날은 14%만 잡힘) 마감 12시간 뒤에 조회한다.
"""

import json
import os
import urllib.request
from datetime import datetime, timedelta, timezone

import boto3

# Cost Explorer의 이름을 읽기 쉽게 바꿔 표시한다. 목록에 없으면 원래 이름 그대로 나온다.
SERVICE_LABELS = {
    "Amazon Elastic Compute Cloud - Compute": "EC2",
    "EC2 - Other": "EC2 기타(EBS·데이터 전송)",
    "Amazon Elastic Container Service for Kubernetes": "EKS",
    "Amazon Relational Database Service": "RDS",
    "Amazon ElastiCache": "ElastiCache",
    "Amazon Elastic Load Balancing": "ELB",
    "Amazon Virtual Private Cloud": "VPC",
    "AWS Secrets Manager": "Secrets Manager",
    "Amazon Simple Storage Service": "S3",
    "AWS Key Management Service": "KMS",
    "AmazonCloudWatch": "CloudWatch",
    "Amazon EC2 Container Registry (ECR)": "ECR",
}
# 사용 유형(리전 접두어 뺀 것)의 앞부분 → 표시 이름. {}에는 콜론 뒤(인스턴스 종류)가 들어간다.
USAGE_LABELS = {
    "BoxUsage:": "{} 온디맨드",
    "SpotUsage:": "{} 스팟",
    "AmazonEKS-Hours:perCluster": "클러스터 고정 요금",
    "InstanceUsage:": "{} 인스턴스",
    "NodeUsage:": "{} 노드",
    "LoadBalancerUsage": "로드밸런서",
    "PublicIPv4:InUseAddress": "공인 IPv4",
    "NatGateway-Hours": "NAT Gateway",
    "NatGateway-Bytes": "NAT Gateway 처리량",
    "EBS:VolumeUsage.gp3": "EBS gp3 볼륨",
    "DataTransfer-Regional-Bytes": "AZ 간 전송",
    "RDS:GP3-Storage": "스토리지",
    "RDS:ChargedBackupUsage": "백업",
    "AWSSecretsManager-Secrets": "시크릿",
    "Requests-Tier1": "쓰기 요청",
    "TimedStorage-ByteHrs": "저장 용량",
    "KMS-Keys": "키",
    "CW:GMD-Metrics": "GetMetricData 조회",
}
REGION_PREFIXES = ("APN2-", "ap-northeast-2-")
EC2_SERVICE = "Amazon Elastic Compute Cloud - Compute"
# EC2 인스턴스의 Name 태그 → 역할. Karpenter 노드는 Name이 노드 이름이라 nodepool 태그로 가린다.
ROLE_LABELS = {"core": "코어 노드", "lunote-nat": "NAT"}
DISCORD_MAX_LENGTH = 2000


def usage_label(usage_type, quantity, unit):
    """사용 유형을 표시 이름으로 바꾸고, 시간 단위면 대수(24시간 = 1)나 시간을 붙인다."""
    for prefix in REGION_PREFIXES:
        usage_type = usage_type.removeprefix(prefix)
    label = usage_type
    for prefix, template in USAGE_LABELS.items():
        if usage_type.startswith(prefix):
            label = template.format(usage_type[len(prefix) :])
            break
    if unit == "Hrs":
        # 하루 종일 켜져 있던 것만 대수로 센다. 중간에 뜨거나 내려간 것은 시간으로 보여 준다.
        count = quantity / 24
        label += f" ×{count:.0f}" if abs(count - round(count)) < 0.01 and count >= 1 else f" {quantity:.0f}시간"
    return label


def daily_costs(ce, day):
    """day 하루의 비용을 {서비스: [(사용 유형 표시 이름, 금액)]}으로 돌려준다."""
    costs = {}
    params = {
        "TimePeriod": {"Start": day.isoformat(), "End": (day + timedelta(days=1)).isoformat()},
        "Granularity": "DAILY",
        "Metrics": ["UnblendedCost", "UsageQuantity"],
        "GroupBy": [{"Type": "DIMENSION", "Key": "SERVICE"}, {"Type": "DIMENSION", "Key": "USAGE_TYPE"}],
    }
    while True:
        page = ce.get_cost_and_usage(**params)
        for result in page["ResultsByTime"]:
            for group in result["Groups"]:
                service, usage_type = group["Keys"]
                usage = group["Metrics"]["UsageQuantity"]
                label = usage_label(usage_type, float(usage["Amount"]), usage["Unit"])
                amount = float(group["Metrics"]["UnblendedCost"]["Amount"])
                costs.setdefault(service, []).append((label, amount))
        if "NextPageToken" not in page:
            break
        params["NextPageToken"] = page["NextPageToken"]
    return costs


def ec2_role_costs(ce, day):
    """day 하루의 EC2 비용을 {역할: 금액}으로 돌려준다. 비용 할당 태그 Name·karpenter.sh/nodepool 기준."""
    params = {
        "TimePeriod": {"Start": day.isoformat(), "End": (day + timedelta(days=1)).isoformat()},
        "Granularity": "DAILY",
        "Metrics": ["UnblendedCost"],
        "Filter": {"Dimensions": {"Key": "SERVICE", "Values": [EC2_SERVICE]}},
        "GroupBy": [{"Type": "TAG", "Key": "Name"}, {"Type": "TAG", "Key": "karpenter.sh/nodepool"}],
    }
    roles = {}
    while True:
        page = ce.get_cost_and_usage(**params)
        for result in page["ResultsByTime"]:
            for group in result["Groups"]:
                # 키는 "태그 키$값" 꼴이고, 태그가 없으면 값이 비어 있다.
                name, nodepool = (key.split("$", 1)[1] for key in group["Keys"])
                role = "스팟 노드" if nodepool else ROLE_LABELS.get(name, name or "태그 없음")
                roles[role] = roles.get(role, 0) + float(group["Metrics"]["UnblendedCost"]["Amount"])
        if "NextPageToken" not in page:
            break
        params["NextPageToken"] = page["NextPageToken"]
    return roles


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
    totals = {service: sum(amount for _, amount in usages) for service, usages in costs.items()}
    next_day = day + timedelta(days=1)
    lines = [
        f"**AWS 비용 {day:%m/%d}** (KST {day:%m/%d} 09:00 ~ {next_day:%m/%d} 09:00)",
        f"합계 **${sum(totals.values()):.2f}**",
    ]
    # 반올림해 $0.00이 되는 줄은 뺀다.
    for service, total in sorted(totals.items(), key=lambda item: item[1], reverse=True):
        if total < 0.005:
            continue
        lines.append(f"- **{SERVICE_LABELS.get(service, service)}** ${total:.2f}")
        if service == EC2_SERVICE:
            roles = sorted(ec2_role_costs(ce, day).items(), key=lambda item: item[1], reverse=True)
            shown = " · ".join(f"{role} ${amount:.2f}" for role, amount in roles if amount >= 0.005)
            if shown:
                lines.append(f"  - 역할별: {shown}")
        for label, amount in sorted(costs[service], key=lambda item: item[1], reverse=True):
            if amount >= 0.005:
                lines.append(f"  - {label} ${amount:.2f}")
    # 보고 대상일이 말일이면 그 달 합계를 붙인다 — 세금·크레딧은 월초에 확정되므로 청구서와 조금 다를 수 있다.
    if next_day.day == 1:
        lines.append(f"{day.month}월 합계 **${month_total(ce, day):.2f}**")
    # 디스코드는 2000자를 넘는 메시지를 거절한다.
    return "\n".join(lines)[:DISCORD_MAX_LENGTH]


def handler(event, context):
    # Cost Explorer API는 us-east-1 엔드포인트만 있다.
    ce = boto3.client("ce", region_name="us-east-1")
    yesterday = datetime.now(timezone.utc).date() - timedelta(days=1)
    message = build_message(ce, yesterday)

    secret = boto3.client("secretsmanager").get_secret_value(SecretId=os.environ["WEBHOOK_SECRET_ID"])
    webhook_url = json.loads(secret["SecretString"])["webhook-url"]
    request = urllib.request.Request(
        webhook_url,
        # Name 태그 값이 그대로 실리므로 @everyone 같은 멘션이 울리지 않게 막는다.
        data=json.dumps({"content": message, "allowed_mentions": {"parse": []}}).encode(),
        # 디스코드는 기본 Python-urllib User-Agent를 403으로 막는다.
        headers={"Content-Type": "application/json", "User-Agent": "lunote-cost-report"},
    )
    urllib.request.urlopen(request, timeout=10)
