"""ECS API 배포 Lambda — "이 이미지 태그를 이 환경에 배포하라"는 요청만 받는다.

CI(GitHub Actions)가 태스크 정의를 직접 등록하지 못하게 하려고 사이에 둔다. staging과 prod가 서버 한 대를
공유하므로, 임의의 컨테이너 설정(특권·호스트 마운트)을 등록·실행할 수 있는 주체는 사실상 서버 전체 권한을 갖는다.
이 함수는 Terraform이 등록한 태스크 정의 리비전(환경 변수로 받은 ARN)을 원본으로 삼아 **이미지 태그만** 바꾼다.

입력: {"tag": "<git SHA 12~40자>"}
순서: 이미지 확인 → 마이그레이션·API 태스크 정의 새 리비전 등록 → 마이그레이션 실행(종료 코드 0 확인) → 서비스 갱신.
서비스 안정화 대기와 롤백 감지는 호출한 쪽(scripts/ecs-deploy.sh)이 한다.
"""

import os
import re
import time

import boto3

CLUSTER = os.environ["CLUSTER"]
SERVICE = os.environ["SERVICE"]
API_BASE = os.environ["API_BASE_TASK_DEFINITION"]
MIGRATE_BASE = os.environ["MIGRATE_BASE_TASK_DEFINITION"]
REPO_NAME = os.environ["ECR_REPOSITORY_NAME"]
REPO_URL = os.environ["ECR_REPOSITORY_URL"]
LOG_GROUP = os.environ["LOG_GROUP"]

TAG_RE = re.compile(r"^[0-9a-f]{12,40}$")

# describe 결과에서 register로 그대로 넘기는 필드 — 나머지(ARN·리비전·상태 등)는 버린다
COPY_KEYS = ("family", "taskRoleArn", "executionRoleArn", "networkMode", "containerDefinitions", "volumes")

ecs = boto3.client("ecs")
ecr = boto3.client("ecr")
logs = boto3.client("logs")


def register(base_arn, image):
    """원본 리비전에서 API 이미지 하나만 바꿔 새 리비전을 등록한다."""
    base = ecs.describe_task_definition(taskDefinition=base_arn)["taskDefinition"]
    args = {k: base[k] for k in COPY_KEYS if base.get(k)}
    swapped = 0
    for container in args["containerDefinitions"]:
        if container["image"].rsplit(":", 1)[0] == REPO_URL:
            container["image"] = image
            swapped += 1
    if swapped != 1:
        raise RuntimeError(f"{base['family']}: {REPO_NAME} 이미지를 쓰는 컨테이너가 {swapped}개다(1개여야 한다)")
    return ecs.register_task_definition(**args)["taskDefinition"]["taskDefinitionArn"]


def migration_logs(task_id):
    # 로그 드라이버가 non-blocking이라 종료 직후에는 아직 안 올라왔을 수 있다 — 참고용
    try:
        events = logs.get_log_events(
            logGroupName=LOG_GROUP, logStreamName=f"migrate/migrate/{task_id}", startFromHead=True, limit=100
        )["events"]
        return [e["message"] for e in events]
    except logs.exceptions.ResourceNotFoundException:
        return []


def handler(event, context):
    tag = event.get("tag", "") if isinstance(event, dict) else ""
    if not TAG_RE.match(tag):
        raise ValueError("tag는 git SHA(소문자 16진수 12~40자)여야 한다")

    # 없는 태그면 ImageNotFoundException으로 여기서 끝난다
    ecr.describe_images(repositoryName=REPO_NAME, imageIds=[{"imageTag": tag}])
    image = f"{REPO_URL}:{tag}"

    migrate_arn = register(MIGRATE_BASE, image)
    api_arn = register(API_BASE, image)

    run = ecs.run_task(
        cluster=CLUSTER, taskDefinition=migrate_arn, launchType="EC2", startedBy=f"deploy-{tag[:12]}"
    )
    if not run["tasks"]:
        raise RuntimeError(f"마이그레이션 태스크를 띄우지 못했다: {run['failures']}")
    task_arn = run["tasks"][0]["taskArn"]
    task_id = task_arn.rsplit("/", 1)[1]

    while True:
        task = ecs.describe_tasks(cluster=CLUSTER, tasks=[task_arn])["tasks"][0]
        if task["lastStatus"] == "STOPPED":
            break
        if context.get_remaining_time_in_millis() < 30_000:
            # 내버려 두면 태스크가 계속 돈다(k8s Job의 activeDeadlineSeconds에 해당하는 장치)
            ecs.stop_task(cluster=CLUSTER, task=task_arn, reason="migration deadline exceeded")
            raise RuntimeError(
                f"마이그레이션이 제한 시간 안에 끝나지 않아 중지했다(태스크 {task_id}, 상태 {task['lastStatus']}) — 서비스는 갱신하지 않았다"
            )
        time.sleep(5)

    exit_code = task["containers"][0].get("exitCode")
    if exit_code != 0:
        # 로그는 실패했을 때만 돌려준다 — 호출한 쪽(공개 저장소의 Actions 로그)에 그대로 찍힌다
        raise RuntimeError(
            f"마이그레이션 실패(종료 코드 {exit_code}, {task.get('stoppedReason')}) — 서비스는 갱신하지 않았다\n"
            + "\n".join(migration_logs(task_id)[-40:])
        )

    ecs.update_service(cluster=CLUSTER, service=SERVICE, taskDefinition=api_arn)
    return {"taskDefinition": api_arn, "migrationTask": task_id}
