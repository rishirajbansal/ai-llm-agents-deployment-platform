# k6 with the load test scripts baked in: the Fargate task has no internet route, so nothing is fetched at runtime.
# Built and pushed by `make loadtest-image` (multi-arch base; the task runs on X86_64).
ARG K6_VERSION=1.3.0
FROM grafana/k6:${K6_VERSION}
COPY *.js /scripts/
# The image's entrypoint is "k6"; the script, profile and target come from the task override (run_loadtest.sh).
CMD ["run", "--quiet", "/scripts/gateway.js"]
