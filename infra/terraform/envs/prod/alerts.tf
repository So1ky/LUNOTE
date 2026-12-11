# 클러스터 밖에서 나가는 알림 경로. Alertmanager → 디스코드는 NAT를 거치므로 NAT가 죽어 있는 동안에는
# 클러스터 안에서 만든 알림이 전달되지 않는다 — NAT 자체의 장애는 CloudWatch 알람 → SNS → 이메일로 받는다.
resource "aws_sns_topic" "alerts" {
  name = "lunote-alerts"
}

# 저장소가 공개라 주소를 코드에 두지 않는다 — gitignore된 local.auto.tfvars에 alert_email을 적는다.
# apply 뒤 AWS가 보내는 확인 메일의 링크를 눌러야 구독이 활성화된다.
resource "aws_sns_topic_subscription" "alerts_email" {
  count = var.alert_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# NAT 인스턴스가 3분째 없다 = ASG의 자동 교체가 실패했다. 정상 교체는 약 55초(2026-12-02 실측)라 울리지 않는다.
# 지표가 끊겨도(ASG 삭제 등) 울리도록 missing을 breaching으로 본다.
resource "aws_cloudwatch_metric_alarm" "nat_instance_down" {
  count = module.vpc.nat_instance_asg_name == null ? 0 : 1

  alarm_name        = "lunote-nat-instance-down"
  alarm_description = "fck-nat 인스턴스가 3분째 InService가 아니다 — 프라이빗 서브넷 아웃바운드 중단. ASG lunote-nat 활동 기록을 확인하고, 복구가 안 되면 use_nat_instance=false로 NAT Gateway 복귀"

  namespace   = "AWS/AutoScaling"
  metric_name = "GroupInServiceInstances"
  dimensions  = { AutoScalingGroupName = module.vpc.nat_instance_asg_name }
  statistic   = "Minimum"
  period      = 60

  comparison_operator = "LessThanThreshold"
  threshold           = 1
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}
