#!/usr/bin/env bash
# Read-only check of Phase 1 (network + FastAPI on ECS Fargate calling Bedrock) in a deployed environment.
# Changes nothing. Run from the repo root in Git Bash or WSL, with the AWS CLI logged in to the account:
#
#   scripts/verify_phase1.sh            # ENV=dev by default
#   ENV=prod scripts/verify_phase1.sh
#
# Paste the whole output back for review. It contains resource IDs but no secrets.
set -uo pipefail

ENV="${ENV:-dev}"
# Keep a copy of everything printed in reports/ (git-ignored), so it can be reviewed without copy-paste.
mkdir -p reports
LOGFILE="reports/verify-phase1-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { $TF output -raw "$1" 2>/dev/null; }

echo "== Phase 1 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
command -v aws >/dev/null || { echo "aws CLI not found"; exit 2; }
command -v terraform >/dev/null || { echo "terraform not found"; exit 2; }

ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || { echo "AWS CLI not logged in"; exit 2; }
REPO=$(out ecr_repository_url)
[ -n "$REPO" ] || { echo "No Terraform outputs in infra/envs/$ENV: run this where you ran terraform apply"; exit 2; }
REGION=$(echo "$REPO" | cut -d. -f4)
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
info "account $ACCOUNT, region $REGION"

echo; echo "== 1. What Terraform has created"
STATE=$($TF state list 2>/dev/null | sed 's/^module\.platform\.//')  # everything sits in module "platform" (infra/platform)
info "$(echo "$STATE" | grep -c .) resources in state"
for m in network llm_service gateway gateway_db gateway_redis 'gpu_inference\[0\]'; do
  n=$(echo "$STATE" | grep -c "^module\.$m\.")
  info "module.${m//\\/}: $n resources"
done
extra=$(echo "$STATE" | grep -cE '^module\.(gateway|gateway_db|gateway_redis|gpu_inference)')
if [ "$extra" -gt 0 ]; then
  wn "resources beyond Phase 1 exist (gateway / RDS / Redis / GPU): they cost money; see the notes at the end"
else
  ok "only Phase 1 modules (network, llm_service) are deployed"
fi

echo; echo "== 2. ECS service"
CLUSTER=$(out cluster_name); SERVICE=$(out service_name)
read -r DESIRED RUNNING ROLLOUT TD < <(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[desiredCount,runningCount,deployments[?status==`PRIMARY`]|[0].rolloutState,taskDefinition]' --output text)
info "$CLUSTER/$SERVICE desired=$DESIRED running=$RUNNING rollout=$ROLLOUT"
[ "$RUNNING" -ge 1 ] 2>/dev/null && [ "$RUNNING" = "$DESIRED" ] && ok "tasks running ($RUNNING/$DESIRED)" || bad "running tasks $RUNNING of $DESIRED"
[ "$ROLLOUT" = "COMPLETED" ] && ok "last deployment completed" || bad "deployment rollout state: $ROLLOUT"
info "last events:"
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].events[:3].message' --output text | tr '\t' '\n' | sed 's/^/        /'

echo; echo "== 3. Load balancer and targets"
TG=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].loadBalancers[0].targetGroupArn' --output text)
LB=$(aws elbv2 describe-target-groups --target-group-arns "$TG" --query 'TargetGroups[0].LoadBalancerArns[0]' --output text)
read -r SCHEME < <(aws elbv2 describe-load-balancers --load-balancer-arns "$LB" --query 'LoadBalancers[0].Scheme' --output text)
[ "$SCHEME" = "internal" ] && ok "ALB is internal" || bad "ALB scheme is $SCHEME (expected internal)"
IDLE=$(aws elbv2 describe-load-balancer-attributes --load-balancer-arn "$LB" --query 'Attributes[?Key==`idle_timeout.timeout_seconds`].Value' --output text)
[ "$IDLE" -ge 300 ] 2>/dev/null && ok "ALB idle timeout ${IDLE}s (long streams)" || wn "ALB idle timeout ${IDLE}s, expected 300"
HEALTH=$(aws elbv2 describe-target-health --target-group-arn "$TG" --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)
info "target health: $HEALTH"
if [ -n "$HEALTH" ] && ! echo "$HEALTH" | tr '\t' '\n' | grep -qvx healthy; then ok "all targets healthy"; else bad "not all targets healthy: $HEALTH"; fi

echo; echo "== 4. Network: private, no internet route"
SUBNETS=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].networkConfiguration.awsvpcConfiguration.subnets' --output text)
PUBIP=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].networkConfiguration.awsvpcConfiguration.assignPublicIp' --output text)
VPC=$(aws ec2 describe-subnets --subnet-ids $SUBNETS --query 'Subnets[0].VpcId' --output text)
info "vpc $VPC, subnets $SUBNETS"
[ "$PUBIP" = "DISABLED" ] && ok "tasks get no public IP" || bad "assignPublicIp=$PUBIP"
NAT=$(aws ec2 describe-nat-gateways --filter Name=vpc-id,Values="$VPC" Name=state,Values=available,pending --query 'length(NatGateways)' --output text)
IGW=$(aws ec2 describe-internet-gateways --filters Name=attachment.vpc-id,Values="$VPC" --query 'length(InternetGateways)' --output text)
[ "$NAT" = "0" ] && ok "no NAT gateway" || wn "$NAT NAT gateway(s) in the VPC"
[ "$IGW" = "0" ] && ok "no internet gateway" || wn "internet gateway attached to the VPC"
ROUTES=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=$(echo $SUBNETS | tr ' ' ',') \
  --query 'RouteTables[].Routes[?DestinationCidrBlock==`0.0.0.0/0`].[GatewayId,NatGatewayId]' --output text | grep -v '^$' | grep -vc None)
[ "$ROUTES" = "0" ] && ok "private route tables have no 0.0.0.0/0 route" || bad "a default route exists in the task subnets"
EPS=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" --query 'VpcEndpoints[].[ServiceName,State,PrivateDnsEnabled]' --output text)
for svc in bedrock-runtime ecr.api ecr.dkr logs secretsmanager s3; do
  line=$(echo "$EPS" | grep -E "\.${svc//./\\.}[[:space:]]")
  if echo "$line" | grep -q available; then ok "VPC endpoint $svc available"; else bad "VPC endpoint $svc missing or not available"; fi
done
echo "$EPS" | awk '$1 !~ /s3$/ && $3 != "True" {print "      private DNS off: " $1}'

echo; echo "== 5. Task definition and IAM"
read -r IMAGE ROFS < <(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].[image,readonlyRootFilesystem]' --output text)
MODEL=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[0].environment[?name==`MODEL_ID`].value' --output text)
ROLE=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.taskRoleArn' --output text | awk -F/ '{print $NF}')
info "image $IMAGE"; info "MODEL_ID $MODEL"; info "task role $ROLE"
case "$IMAGE" in *:latest) wn "image tag is latest; deploy with a git SHA tag (make deploy does)";; *) ok "image pinned to a tag";; esac
[ "$ROFS" = "True" ] && ok "read-only root filesystem" || info "root filesystem writable (expected in dev while ECS Exec is on)"
RES=$(aws iam get-role-policy --role-name "$ROLE" --policy-name app --query 'PolicyDocument.Statement[?Sid==`InvokeSelectedModels`].Resource' --output text 2>/dev/null)
info "task role may invoke: $RES"
if echo "$RES" | tr '\t' '\n' | grep -qx '\*'; then bad "task role can invoke any model (*)";
elif echo "$RES" | grep -q "$MODEL"; then ok "task role limited to the configured model"; else bad "task role does not cover $MODEL"; fi
BASE=$(echo "$MODEL" | sed -E 's/^(us|eu|apac|global|jp|au|ca|in)\.//')
LIFE=$(aws bedrock get-foundation-model --model-identifier "$BASE" --query 'modelDetails.modelLifecycle.status' --output text 2>/dev/null || true)
[ -n "$LIFE" ] && info "Bedrock model lifecycle: $LIFE"

echo; echo "== 6. Image scan"
TAG="${IMAGE##*:}"; REPONAME="${IMAGE#*/}"; REPONAME="${REPONAME%%:*}"
SCAN=$(aws ecr describe-image-scan-findings --repository-name "$REPONAME" --image-id imageTag="$TAG" \
  --query 'imageScanFindings.findingSeverityCounts' --output json 2>/dev/null | tr -d ' \n')
info "scan findings: ${SCAN:-none reported}"
echo "$SCAN" | grep -q '"CRITICAL"' && wn "critical CVEs in the image" || ok "no critical CVEs reported"

echo; echo "== 7. Real traffic in the logs (last 24 h)"
LOG=$(out log_group_name)
SINCE=$(( ($(date +%s) - 86400) * 1000 ))
LAST=$(aws logs filter-log-events --log-group-name "$LOG" --start-time "$SINCE" --filter-pattern '"stream_complete"' \
  --query 'events[-1].message' --output text 2>/dev/null)
ERRS=$(aws logs filter-log-events --log-group-name "$LOG" --start-time "$SINCE" --filter-pattern '?"bedrock_error" ?"bedrock_unreachable" ?"stream_error"' \
  --query 'length(events)' --output text 2>/dev/null)
if [ -n "$LAST" ] && [ "$LAST" != "None" ]; then
  info "latest: $LAST"
  echo "$LAST" | grep -q '"outcome": *"complete"' && ok "a streamed request reached Bedrock and completed" || wn "latest stream did not complete"
else
  wn "no streamed request in the last 24 h: run the test below, then run this script again"
fi
[ "${ERRS:-0}" = "0" ] && ok "no Bedrock errors logged" || wn "$ERRS Bedrock/stream errors logged in 24 h (make logs)"

echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
echo "      saved to $LOGFILE"
cat <<NOTE

Test from inside the VPC (needs the Session Manager plugin), then run this script again:
  TASK=\$(aws ecs list-tasks --cluster $CLUSTER --service-name $SERVICE --query 'taskArns[0]' --output text)
  aws ecs execute-command --cluster $CLUSTER --task \$TASK --container api --interactive \\
    --command "python -m app.client 'Explain VPC endpoints in two sentences'"
NOTE
[ "$extra" -gt 0 ] && cat <<NOTE

Resources beyond Phase 1 are deployed. If you didn't mean to, remove them (Phase 1 stays):
  make destroy-phase-2 ENV=$ENV     # phases 4 and 3 first, then the gateway, RDS, Redis
  make destroy-phase-3 ENV=$ENV     # only the GPU tier
NOTE
exit $(( fail > 0 ))
