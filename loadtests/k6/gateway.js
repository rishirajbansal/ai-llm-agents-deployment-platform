// k6 load test for the LiteLLM gateway, run as a one-off Fargate task inside the VPC (make loadtest).
//
// Env (set by scripts/run_loadtest.sh through the ECS task override):
//   TARGET_URL          gateway ALB, e.g. http://internal-llm-gw-dev-alb-....elb.amazonaws.com
//   LITELLM_MASTER_KEY  injected from Secrets Manager by the task definition; only used to create and delete
//                       a temporary key with a budget cap, which carries the test traffic
//   PROFILE             smoke | load | stress | spike (default load)
//   MODEL               gateway alias (default fast)
//   P95_MS              p95 latency threshold in ms (default 6000)
//   MAX_BUDGET_USD      budget of the temporary key (default 10): the test stops costing money there
//
// Every call goes through the guardrail (~$0.0008) and the model, so "load" (~5,000 calls) costs about $4.
// No remote imports: the task has no internet route.

import http from 'k6/http';
import { check } from 'k6';
import { Counter } from 'k6/metrics';

const BASE = (__ENV.TARGET_URL || '').replace(/\/$/, '');
const MASTER = __ENV.LITELLM_MASTER_KEY || '';
const MODEL = __ENV.MODEL || 'fast';
const PROFILE = __ENV.PROFILE || 'load';
const P95_MS = Number(__ENV.P95_MS || 6000);
const MAX_BUDGET = Number(__ENV.MAX_BUDGET_USD || 10);

// Arrival-rate profiles: requests per second regardless of latency, like real users (closed loops hide slowness).
const PROFILES = {
  smoke: { executor: 'constant-arrival-rate', rate: 1, timeUnit: '1s', duration: '1m', preAllocatedVUs: 5, maxVUs: 10 },
  load: {
    executor: 'ramping-arrival-rate', startRate: 1, timeUnit: '1s', preAllocatedVUs: 20, maxVUs: 80,
    stages: [
      { target: 5, duration: '2m' },   // warm up
      { target: 10, duration: '3m' },  // above one gateway task's scaling target (300 requests/min) -> scale out
      { target: 10, duration: '5m' },  // hold: capacity added, latency should settle
      { target: 0, duration: '1m' },
    ],
  },
  stress: {
    executor: 'ramping-arrival-rate', startRate: 2, timeUnit: '1s', preAllocatedVUs: 40, maxVUs: 200,
    stages: [
      { target: 10, duration: '2m' },
      { target: 20, duration: '3m' },
      { target: 30, duration: '3m' },  // past the gateway max (3 tasks x 5 rps target): find where it breaks
      { target: 30, duration: '2m' },
      { target: 0, duration: '1m' },
    ],
  },
  spike: {
    executor: 'ramping-arrival-rate', startRate: 1, timeUnit: '1s', preAllocatedVUs: 40, maxVUs: 150,
    stages: [
      { target: 2, duration: '1m' },
      { target: 25, duration: '20s' }, // sudden burst: before autoscaling can react
      { target: 25, duration: '2m' },
      { target: 2, duration: '30s' },
      { target: 2, duration: '2m' },
    ],
  },
};

if (!PROFILES[PROFILE]) {
  throw new Error(`unknown PROFILE ${PROFILE}: use ${Object.keys(PROFILES).join(', ')}`);
}

export const options = {
  scenarios: { chat: PROFILES[PROFILE] },
  thresholds: {
    http_req_failed: ['rate<0.02'],
    'http_req_duration{expected_response:true}': [`p(95)<${P95_MS}`],
    checks: ['rate>0.98'],
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  setupTimeout: '60s',
  teardownTimeout: '60s',
};

const PROMPTS = [
  'In one sentence: why does a router drop Wi-Fi clients every hour?',
  'Classify this ticket as billing, technical or shipping: "I was charged twice."',
  'Extract the order ID from: "My order O10422 arrived damaged."',
  'Give two tips to improve Wi-Fi coverage in a small flat.',
  'What does HTTP status 429 mean? One sentence.',
  'Rewrite politely: "Your replacement is late, deal with it."',
  'Name the three non-overlapping 2.4 GHz Wi-Fi channels.',
  'Summarise in one line: customer reports slow internet since a firmware update.',
  'Is "The new firmware fixed everything, thanks!" positive, negative or neutral?',
  'What is the difference between latency and bandwidth? One sentence.',
];

const throttled = new Counter('throttled_429');
const serverErrors = new Counter('server_errors_5xx');
const guardrailBlocked = new Counter('guardrail_blocked');
const budgetExceeded = new Counter('budget_exceeded');
const promptTokens = new Counter('prompt_tokens');
const completionTokens = new Counter('completion_tokens');

function headers(key) {
  return { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' };
}

export function setup() {
  if (!BASE || !MASTER) throw new Error('TARGET_URL and LITELLM_MASTER_KEY are required');
  const res = http.post(`${BASE}/key/generate`, JSON.stringify({
    key_alias: `loadtest-${Date.now()}`, duration: '3h', max_budget: MAX_BUDGET, models: [MODEL],
    metadata: { purpose: 'k6 load test' },
  }), { headers: headers(MASTER) });
  if (res.status !== 200) throw new Error(`could not create the load test key: HTTP ${res.status} ${res.body}`);
  return { key: res.json('key') };
}

export default function (data) {
  const prompt = PROMPTS[Math.floor(Math.random() * PROMPTS.length)];
  const res = http.post(`${BASE}/v1/chat/completions`, JSON.stringify({
    model: MODEL, max_tokens: 64, temperature: 0.2, messages: [{ role: 'user', content: prompt }],
  }), { headers: headers(data.key), timeout: '60s', tags: { name: 'chat' } });

  if (res.status === 429) throttled.add(1);
  if (res.status >= 500) serverErrors.add(1);
  if (res.status === 400 && String(res.body).includes('guardrail')) guardrailBlocked.add(1);
  if (String(res.body).includes('Budget has been exceeded')) budgetExceeded.add(1);
  const ok = check(res, { 'status 200': (r) => r.status === 200 });
  if (ok) {
    const usage = res.json('usage') || {};
    promptTokens.add(usage.prompt_tokens || 0);
    completionTokens.add(usage.completion_tokens || 0);
  }
}

export function teardown(data) {
  http.post(`${BASE}/key/delete`, JSON.stringify({ keys: [data.key] }), { headers: headers(MASTER) });
}

// One JSON line that scripts/run_loadtest.sh reads from CloudWatch Logs.
export function handleSummary(data) {
  const m = data.metrics;
  const v = (name, stat) => (m[name] && m[name].values && m[name].values[stat] !== undefined ? m[name].values[stat] : null);
  const thresholds = {};
  for (const [name, metric] of Object.entries(m)) {
    if (metric.thresholds) {
      for (const [expr, result] of Object.entries(metric.thresholds)) thresholds[`${name}: ${expr}`] = result.ok;
    }
  }
  const summary = {
    profile: PROFILE, model: MODEL, target: BASE, p95_threshold_ms: P95_MS,
    requests: v('http_reqs', 'count'), requests_per_s: v('http_reqs', 'rate'),
    failed_rate: v('http_req_failed', 'rate'), checks_rate: v('checks', 'rate'),
    latency_ms: {
      avg: v('http_req_duration', 'avg'), p50: v('http_req_duration', 'med'), p90: v('http_req_duration', 'p(90)'),
      p95: v('http_req_duration', 'p(95)'), p99: v('http_req_duration', 'p(99)'), max: v('http_req_duration', 'max'),
    },
    throttled_429: v('throttled_429', 'count') || 0, server_errors_5xx: v('server_errors_5xx', 'count') || 0,
    guardrail_blocked: v('guardrail_blocked', 'count') || 0, budget_exceeded: v('budget_exceeded', 'count') || 0,
    prompt_tokens: v('prompt_tokens', 'count') || 0, completion_tokens: v('completion_tokens', 'count') || 0,
    dropped_iterations: v('dropped_iterations', 'count') || 0, vus_max: v('vus_max', 'value'),
    thresholds, passed: Object.values(thresholds).every(Boolean),
  };
  return { stdout: `\nK6_SUMMARY ${JSON.stringify(summary)}\n` };
}
