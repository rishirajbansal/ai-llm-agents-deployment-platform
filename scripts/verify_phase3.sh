#!/usr/bin/env bash
# Phase 3 check: self-hosted vLLM on ECS GPU instances, weights from S3, working-hours schedule, LiteLLM private
# route, and a benchmark of the same prompt on Bedrock and vLLM through one gateway (time to first token, tokens/s).
# Run from the repo root in Git Bash or WSL, logged in to AWS, during the GPU schedule (or after make gpu-on), with
# a gateway image that contains gateway/phase3_test.py (make deploy). Read-only apart from the test completions.
#
#   scripts/verify_phase3.sh            # or: make verify-phase3 ENV=dev
#   RUNS=5 scripts/verify_phase3.sh     # more timed runs per route
set -uo pipefail

ENV="${ENV:-dev}"
mkdir -p reports
LOGFILE="reports/verify-phase3-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee "$LOGFILE") 2>&1
TF="terraform -chdir=infra/envs/$ENV"
pass=0; warn=0; fail=0
ok()   { echo "PASS  $*"; pass=$((pass+1)); }
wn()   { echo "WARN  $*"; warn=$((warn+1)); }
bad()  { echo "FAIL  $*"; fail=$((fail+1)); }
info() { echo "      $*"; }
out()  { $TF output -raw "$1" 2>/dev/null; }

echo "== Phase 3 check: env=$ENV, $(date -u +%Y-%m-%dT%H:%MZ)"
for c in aws terraform session-manager-plugin; do command -v $c >/dev/null || { echo "$c not found"; exit 2; }; done
aws sts get-caller-identity >/dev/null 2>&1 || { echo "AWS CLI not logged in"; exit 2; }
CLUSTER=$(out gpu_cluster_name); SERVICE=$(out gpu_service_name); ASG=$(out gpu_autoscaling_group_name)
[ -n "$CLUSTER" ] || { echo "No gpu_* outputs in infra/envs/$ENV: is enable_gpu_inference true and applied?"; exit 2; }
VLLM_REPO=$(out gpu_vllm_ecr_repository_url); SYNC_REPO=$(out gpu_weights_sync_ecr_repository_url)
WEIGHTS=$(out gpu_weights_s3_uri); LOG=$(out gpu_log_group_name)
export AWS_REGION=$(echo "$VLLM_REPO" | cut -d. -f4) AWS_DEFAULT_REGION=$(echo "$VLLM_REPO" | cut -d. -f4)
info "region $AWS_REGION, cluster $CLUSTER, ASG $ASG"
info "schedule: $(out gpu_schedule)"

echo; echo "== 1. Images and weights"
TD=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].taskDefinition' --output text)
VIMG=$(aws ecs describe-task-definition --task-definition "$TD" --query 'taskDefinition.containerDefinitions[?name==`vllm`].image' --output text)
VTAG="${VIMG##*:}"; info "vLLM image in task definition: $VIMG"
aws ecr describe-images --repository-name "${VLLM_REPO#*/}" --image-ids imageTag="$VTAG" >/dev/null 2>&1 \
  && ok "vLLM image $VTAG is in ECR" || bad "vLLM image $VTAG not in ECR: run make gpu-images VLLM_TAG=$VTAG"
aws ecr describe-images --repository-name "${SYNC_REPO#*/}" --image-ids imageTag=latest >/dev/null 2>&1 \
  && ok "weights-sync image is in ECR" || bad "weights-sync image missing: run make gpu-images"
SUM=$(aws s3 ls "$WEIGHTS" --recursive --summarize 2>/dev/null)
FILES=$(echo "$SUM" | awk '/Total Objects/ {print $3}'); BYTES=$(echo "$SUM" | awk '/Total Size/ {print $3}')
info "weights at $WEIGHTS: ${FILES:-0} files, $(( ${BYTES:-0} / 1000000000 )) GB"
echo "$SUM" | grep -q "config.json" && echo "$SUM" | grep -q "\.safetensors" \
  && ok "weights uploaded (config.json + safetensors)" || bad "weights missing: run make gpu-weights"

echo; echo "== 2. GPU instances (Auto Scaling group + ECS capacity provider)"
read -r MIN MAX DES < <(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].[MinSize,MaxSize,DesiredCapacity]' --output text)
INST=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,InstanceType,LifecycleState,AvailabilityZone]' --output text)
info "ASG min=$MIN max=$MAX desired=$DES"; [ -n "$INST" ] && echo "$INST" | sed 's/^/      /'
if [ "$MAX" = "0" ]; then wn "ASG max is 0: outside the schedule. Run make gpu-on ENV=$ENV and retry in ~15 min"; fi
if echo "$INST" | grep -q InService; then ok "GPU instance in service"; else
  bad "no GPU instance in service"
  info "latest Auto Scaling activities (why no instance started):"
  aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" --max-items 3 \
    --query 'Activities[].[StartTime,StatusCode,StatusMessage]' --output text | cut -c1-300 | sed 's/^/        /'
fi
CI=$(aws ecs list-container-instances --cluster "$CLUSTER" --query 'containerInstanceArns' --output text)
if [ -n "$CI" ] && [ "$CI" != "None" ]; then
  GPUS=$(aws ecs describe-container-instances --cluster "$CLUSTER" --container-instances $CI \
    --query 'containerInstances[].registeredResources[?name==`GPU`].stringSetValue[]' --output text | wc -w)
  AGENT=$(aws ecs describe-container-instances --cluster "$CLUSTER" --container-instances $CI --query 'containerInstances[0].agentConnected' --output text)
  [ "$GPUS" -ge 1 ] && ok "instance registered in ECS with $GPUS GPU(s)" || bad "ECS sees no GPU on the instance"
  [ "$AGENT" = "True" ] && ok "ECS agent connected (ecs / ecs-agent / ecs-telemetry endpoints work)" || bad "ECS agent not connected"
else bad "no container instance registered in $CLUSTER"; fi
LTID=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification.LaunchTemplateId' --output text)
read -r TOKENS VOL ENC < <(aws ec2 describe-launch-template-versions --launch-template-id "$LTID" --versions '$Latest' \
  --query 'LaunchTemplateVersions[0].LaunchTemplateData.[MetadataOptions.HttpTokens,BlockDeviceMappings[0].Ebs.VolumeSize,BlockDeviceMappings[0].Ebs.Encrypted]' --output text)
[ "$TOKENS" = "required" ] && ok "IMDSv2 required on GPU instances" || bad "IMDSv2 not required ($TOKENS)"
[ "$ENC" = "True" ] && ok "root volume encrypted, ${VOL} GiB" || bad "root volume not encrypted"

echo; echo "== 3. vLLM service"
read -r SDES SRUN ROLL < <(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[desiredCount,runningCount,deployments[?status==`PRIMARY`]|[0].rolloutState]' --output text)
info "desired=$SDES running=$SRUN rollout=$ROLL"
[ "$SRUN" -ge 1 ] 2>/dev/null && [ "$SRUN" = "$SDES" ] && ok "vLLM task running" || bad "vLLM running $SRUN of $SDES"
info "last events:"; aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].events[:3].message' --output text | tr '\t' '\n' | sed 's/^/        /'
TG=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query 'services[0].loadBalancers[0].targetGroupArn' --output text)
H=$(aws elbv2 describe-target-health --target-group-arn "$TG" --query 'TargetHealthDescriptions[].TargetHealth.State' --output text)
if [ -n "$H" ] && ! echo "$H" | tr '\t' '\n' | grep -qvx healthy; then ok "vLLM target healthy (/health)"; else bad "vLLM targets: ${H:-none}"; fi
LB=$(aws elbv2 describe-target-groups --target-group-arns "$TG" --query 'TargetGroups[0].LoadBalancerArns[0]' --output text)
SG=$(aws elbv2 describe-load-balancers --load-balancer-arns "$LB" --query 'LoadBalancers[0].SecurityGroups[0]' --output text)
CIDRS=$(aws ec2 describe-security-groups --group-ids "$SG" --query 'SecurityGroups[0].IpPermissions[].IpRanges[].CidrIp' --output text)
[ -z "$CIDRS" ] && ok "vLLM load balancer open only to security groups (the gateway), no CIDRs" || wn "vLLM load balancer also allows CIDRs: $CIDRS"

echo; echo "== 4. Startup logs (last 12 h)"
SINCE=$(( ($(date +%s) - 43200) * 1000 ))
logs() { aws logs filter-log-events --log-group-name "$LOG" --start-time "$SINCE" --filter-pattern "$1" --query 'events[-1].message' --output text 2>/dev/null; }
L=$(logs '"done in"'); [ -n "$L" ] && [ "$L" != "None" ] && ok "weights-sync completed: ${L##*INFO }" || wn "no weights-sync completion in the last 12 h"
L=$(logs '"Application startup complete"'); [ -n "$L" ] && [ "$L" != "None" ] && ok "vLLM server started" || wn "no vLLM startup line in the last 12 h"
for p in '"KV cache"' '"Maximum concurrency"' '"Model loading took"'; do L=$(logs "$p"); [ -n "$L" ] && [ "$L" != "None" ] && info "${L:0:200}"; done
ERR=$(aws logs filter-log-events --log-group-name "$LOG" --start-time "$SINCE" --filter-pattern '?"CUDA out of memory" ?"Traceback" ?"weights sync failed"' --query 'length(events)' --output text 2>/dev/null)
[ "${ERR:-0}" = "0" ] && ok "no CUDA OOM, tracebacks or sync failures logged" || wn "$ERR error lines in $LOG (make gpu-logs)"

echo; echo "== 5. Schedule"
ASGS=$(aws autoscaling describe-scheduled-actions --auto-scaling-group-name "$ASG" --query 'ScheduledUpdateGroupActions[].[ScheduledActionName,Recurrence,TimeZone,MaxSize]' --output text)
echo "$ASGS" | sed 's/^/      /'
echo "$ASGS" | grep -q -- "-stop" && echo "$ASGS" | grep -q -- "-start" && ok "ASG start/stop scheduled actions present" || bad "ASG scheduled actions missing"
SVCS=$(aws application-autoscaling describe-scheduled-actions --service-namespace ecs --resource-id "service/$CLUSTER/$SERVICE" --query 'ScheduledActions[].[ScheduledActionName,Schedule,Timezone]' --output text)
echo "$SVCS" | sed 's/^/      /'
[ "$(echo "$SVCS" | grep -c .)" -ge 2 ] && ok "ECS service start/stop scheduled actions present" || bad "ECS service scheduled actions missing"

echo; echo "== 6. Same prompt on Bedrock and vLLM through the gateway (inside a gateway task)"
GCL=$(out gateway_cluster_name); GSV=$(out gateway_service_name)
GTASK=$(aws ecs list-tasks --cluster "$GCL" --service-name "$GSV" --query 'taskArns[0]' --output text)
aws ecs execute-command --cluster "$GCL" --task "$GTASK" --container litellm --interactive \
  --command "python3 /app/phase3_test.py --runs ${RUNS:-3}" 2>&1 | tee /tmp/phase3_test.out | grep -vE '^(Starting|Exiting|The Session Manager plugin)'
if grep -q "No such file" /tmp/phase3_test.out; then bad "phase3_test.py not in the gateway image: run make deploy ENV=$ENV first"
elif grep -q " 0 failed" /tmp/phase3_test.out; then ok "in-task checks and benchmark passed"
else bad "in-task checks have failures (see above)"; fi

echo; echo "== Summary: $pass passed, $warn warnings, $fail failed"
echo "      saved to $LOGFILE"
exit $(( fail > 0 ))
