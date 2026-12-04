# Runbook: troubleshooting

| Symptom | Likely cause | Check / fix |
|---|---|---|
| Tasks stop with `CannotPullContainerError` | No image for the tag, or ECR/S3 endpoints missing | `aws ecr list-images`; confirm `ecr.api`, `ecr.dkr` and S3 endpoints exist |
| `502` from the API with `AccessDeniedException` in logs | Model access not enabled, or wrong model ID | Enable the model in the Bedrock console; check `bedrock_resource_arns` output |
| `429` responses | Bedrock throttling | Request a quota increase; add fallback models in `gateway/` |
| Streams cut off around 60s | ALB idle timeout too low | `alb_idle_timeout` (default 300) |
| Random 502s under load | App keep-alive shorter than ALB idle timeout | uvicorn `--timeout-keep-alive 310` |
| ECS Exec fails | No `ssmmessages` endpoint, or exec disabled | Add the endpoint; `enable_execute_command = true` (dev only) |
| Gateway `401 Authentication Error` | Missing or wrong key | `Authorization: Bearer $(make -s gateway-key)` |
| Gateway `400 Invalid model name` | Alias not in `gateway/config.yaml` | `GET /v1/models`; callers must send `fast` or `smart` |
| Gateway `AccessDeniedException` | Model access not enabled, or model missing from the IAM policy | Enable all four models in Bedrock; `terraform output gateway_model_ids`; re-apply after config changes |
| Gateway tasks restart at startup | Health check before LiteLLM is ready | Raise `health_check_start_period`; check `make gateway-logs` |
| Gateway slow to start, then works | LiteLLM tried an outbound call (no internet route) | Check logs for the host; keep `LITELLM_LOCAL_MODEL_COST_MAP=True` |
| Many `*-fallback-*` deployments in `x-litellm-model-id` | Primary model throttled | Bedrock quotas for the primary; consider provisioned throughput |
| Gateway tasks fail at startup with Prisma / `P1001` errors | Postgres unreachable or still creating | Egress rule `gateway_to_db`, DB status `available`, `DATABASE_*` env vars |
| `Error connecting to ... Redis` in gateway logs | Redis unreachable, TLS or AUTH mismatch | Egress rule `gateway_to_redis`, `REDIS_SSL=True`, token secret matches |
| Tenant gets `400 Budget has been exceeded` | Team or key `max_budget` reached | `make gateway-spend`; raise it in `tenants.yaml` + `make gateway-tenants`, or wait for the reset |
| Tenant gets `429` | Team or key `rpm_limit` / `tpm_limit` | Same as above; check whether one key or the whole team is hot |
| Tenant can't use `smart` | Key or team `models` doesn't include it | `tenants.yaml` |
| Rate limits higher than configured | Counters not shared (Redis down, so each task counts alone) | Redis errors in logs |
| `make gateway-tenants` can't store keys | Task role lacks Secrets Manager write on the prefix | `terraform output tenant_secret_prefix`; policy `gateway_tenant_secrets` |
| New key lost (store failed after generate) | LiteLLM shows a key once | `POST /key/regenerate` for that alias, then re-run |
| GPU ASG stays at 0 instances in working hours | G-instance vCPU quota is 0, or no capacity in the AZs | Service Quotas "Running On-Demand G and VT instances"; ASG activity history; add instance types |
| GPU instance runs but no task is placed | Instance not registered (ECS endpoints missing) or GPU not detected | `ecs`, `ecs-agent`, `ecs-telemetry` endpoints; `aws ecs list-container-instances`; `ECS_ENABLE_GPU_SUPPORT` |
| Task stops with `CannotPullContainerError` for vLLM | Image not mirrored, or tag differs from `vllm_image_tag` | `make gpu-images VLLM_TAG=...` |
| vLLM container never starts, weights-sync exited 1 | Weights missing in S3 or wrong prefix | `make gpu-logs`; `aws s3 ls $(terraform output -raw gpu_weights_s3_uri)` |
| vLLM exits with CUDA out of memory / KV cache error | Model too big for 24 GB at this context length | Lower `max_model_len`, quantize, or a bigger instance |
| Gateway `private` answers come from Bedrock | GPU tier off (schedule) or unhealthy, fallback to `fast` | `make gpu-status`; `x-litellm-model-id` header |
| vLLM `401` in gateway logs | API key mismatch | Secret `vllm_api_key` vs gateway `VLLM_API_KEY`; force new deployment of both |
| Ingestion Lambda never runs after an upload | Bucket notification missing or file type unsupported | `aws s3api get-bucket-notification-configuration`; only md/txt/html/pdf |
| Ingestion times out connecting to Postgres | Egress/ingress missing for the Lambda SG | `module.rag_ingestion` SG egress `to_db`; `ingestion` entry in the RDS SG |
| Ingestion `AccessDeniedException` from Bedrock | Titan v2 not enabled in Bedrock model access | Enable `amazon.titan-embed-text-v2:0` in the console (Model access) |
| `terraform plan`: "package ... not found" | Ingestion zip not built | `make ingestion-package` |
| `search_docs` returns nothing | No documents ingested yet, or the table was dropped | `make kb-upload`; `make ingestion-logs` |
| Agent `/ready` or invocations return 503 | Init failed: tenant key secret missing, DB unreachable, tool backend env | Message names it; `make gateway-tenants`; `make agent-logs` |
| Agent answers without calling tools | Model alias without tool use (e.g. Gemma behind `smart`) | Keep `AGENT_MODEL=agent` (Nova 2 Lite); check `x-litellm-model-id` for a fallback |
| `409` on `/invocations` | A prompt while an approval is pending, or a resume with none pending | Send `{"resume": {...}}` for the same `thread_id` first |
| AgentCore runtime create fails on subnets | Subnets outside AgentCore AZs | `agentcore_az_ids`; `aws ec2 describe-subnets --query 'Subnets[].AvailabilityZoneId'` |
| AgentCore runtime READY, every invocation 502 after ~60 s, log `Failed to pull image ... starport-layer-bucket` | VPC mode pulls the image through the runtime ENIs; ECR layers come from S3 and the runtime SG had no S3 egress | `runtime_to_s3` egress rule (S3 prefix list) in `module.agentcore`; S3 gateway endpoint on the subnets' route tables |
| AgentCore runtime READY but invocations time out | No route to LiteLLM/RDS/Gateway from the runtime SG | SG egress rules in `module.agentcore`; `bedrock-agentcore.gateway` endpoint exists |
| Tools fail on AgentCore with `gateway denied ... 403` | Runtime role lacks `bedrock-agentcore:InvokeGateway`, or the request isn't signed | `aws_iam_role_policy.runtime`; the agent signs with service `bedrock-agentcore` |
| Gateway target error `Unknown tool` in the mock-tools logs | Tool name prefix not stripped | Lambda reads `bedrockAgentCoreToolName` and keeps the part after `___` |
| `make agentcore-logs` finds no log group | Runtime never started a session yet | Invoke once (`make agentcore-test`) |
| API returns 401 with a valid login | Access token sent instead of the ID token, or wrong app client | Send the **ID** token (`make cognito-token`); `aud` must be `cognito_client_id` |
| Agent returns 401 "invalid token" behind a 200 from API Gateway | Agent's `COGNITO_JWKS` is stale (pool recreated) | `terraform apply` again (re-reads the JWKS) and redeploy the agent task |
| API returns 503 after ~30 s | HTTP API integration timeout (30 s max) | The turn continues and is checkpointed; retry with the same `thread_id`, or shorten the turn |
| User gets 403 approving a draft | User not in the `approvers` group | `aws cognito-idp admin-add-user-to-group ... --group-name approvers` |
| Agent answer is `status: blocked` | Bedrock guardrail blocked input or output | Gateway logs show the guardrail; tune `infra/modules/guardrail` (strength/topics) and bump `version_label` |
| `{EMAIL}` / `{NAME}` placeholders in answers | Guardrail anonymization (by design) | Look customers up by ID, not by e-mail typed into the prompt |
| Tool returns `invalid arguments: ...` | Argument failed validation (pattern, length, enum, unknown field) | Expected for bad input; rules in `services/mock-tools/mock_tools/validation.py` |
| search_docs / ingestion: `PAM authentication failed` | IAM token rejected: user missing `rds_iam`, or `rds-db:connect` ARN wrong | Re-run the bootstrap (`aws lambda invoke --function-name $(terraform output -raw db_bootstrap_function_name) out.json`); check the role's `dbuser:<resource id>/<user>` ARN |
| Agent `checkpoint db login` fails: `permission denied for table checkpoints` | Tables created by the master user before Phase 5 | The bootstrap grants `agent_app` access to them; re-run it |
| `PAM authentication failed for user "litellm"` (the **master** user) from a script or `psql` | By design: the gateway's first start put the master user in `rds_iam` (gateway/db_auth.py), so only IAM tokens sign it in | Use a token: `aws rds generate-db-auth-token --hostname <db> --port 5432 --username litellm`; the gateway and the bootstrap do this themselves |
| Gateway log `{"event": "db_auth", ...}` | One line per start: `mode` iam or password, and why | `mode: password` is a warning (see service-down.md); no line at all = image older than Phase 8 |
| `aws_guardduty_detector` create fails: detector already exists | One detector per account/region | `create_guardduty_detector = false` in `terraform.tfvars` |
| Bedrock invocation logging fails to deliver | Audit bucket or KMS key policy missing the bedrock principal | `module.security` bucket policy / key policy statements `BedrockInvocationLogs` |
| WAF blocks a legitimate large prompt (403) | Core rule set `SizeRestrictions_BODY` (8 KB) | Add it to `common_rules_count_only` in `module.waf` |
| No traces in X-Ray, services fine | collector sidecar missing or can't reach X-Ray | `make verify-phase7`; collector log: `aws logs tail /ecs/<service> --log-stream-name-prefix otel`; `xray` VPC endpoint must exist; `tracing_enabled` output true (run `make otel-image`) |
| Agent and gateway in separate traces | gateway image without the `otel` callback or OTEL_* env | rebuild the gateway image (`make deploy-phase-7`); check `OTEL_EXPORTER=otlp_http` in its task definition |
| Gateway log full of span dumps | LiteLLM `otel` callback with the console exporter | `OTEL_EXPORTER` must be `otlp_http` (collector) or `in_memory` (no collector), set by Terraform |
| `make loadtest`: run-task returns no task / CannotPullContainer | k6 image not pushed | `make loadtest-image ENV=dev` |
| `make evals` fails many cases with `status blocked` | guardrail blocking normal questions | docs/runbooks/guardrail-blocks.md |

Logs: `make logs ENV=dev`, `make gateway-logs ENV=dev`, `make gpu-logs ENV=dev`, `make agent-logs`, `make agentcore-logs`, `make ingestion-logs`. Logs Insights query: see the root README.
