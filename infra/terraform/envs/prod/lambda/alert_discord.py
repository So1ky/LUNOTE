"""SNS(lunote-alerts)로 온 CloudWatch 알람을 디스코드 채널에 한 건씩 전달한다.

이메일 구독과 나란히 붙는다 — 이 함수가 실패해도 이메일은 간다.
"""

import json
import os
import urllib.request

import boto3

STATE_ICONS = {"ALARM": "🔴", "OK": "🟢", "INSUFFICIENT_DATA": "⚪"}
DISCORD_LIMIT = 2000


def build_message(sns):
    try:
        alarm = json.loads(sns["Message"])
        state = alarm["NewStateValue"]
        lines = [f"{STATE_ICONS.get(state, '⚪')} **{state}** {alarm['AlarmName']}"]
        if alarm.get("AlarmDescription"):
            lines.append(alarm["AlarmDescription"])
        lines.append(alarm["NewStateReason"])
    except (ValueError, KeyError, TypeError):
        # 알람 형식이 아닌 메시지(시험 발송 등)는 그대로 보낸다.
        lines = [f"**{sns.get('Subject') or 'lunote-alerts'}**", sns["Message"]]
    return "\n".join(lines)[:DISCORD_LIMIT]


def post(webhook_url, message):
    request = urllib.request.Request(
        webhook_url,
        # 알람 설명·사유가 그대로 실리므로 @everyone 같은 멘션이 울리지 않게 막는다.
        data=json.dumps({"content": message, "allowed_mentions": {"parse": []}}).encode(),
        # 디스코드는 기본 Python-urllib User-Agent를 403으로 막는다.
        headers={"Content-Type": "application/json", "User-Agent": "lunote-alert-discord"},
    )
    urllib.request.urlopen(request, timeout=10)


def handler(event, context):
    secret = boto3.client("secretsmanager").get_secret_value(SecretId=os.environ["WEBHOOK_SECRET_ID"])
    webhook_url = json.loads(secret["SecretString"])["webhook-url"]
    for record in event["Records"]:
        post(webhook_url, build_message(record["Sns"]))
