#!/usr/bin/env bash
# Runs a built image the way docker-compose.yml does (migrate, then start) and
# checks that it serves /healthz, can query the database and shuts down cleanly.
#
# usage: smoke-test.sh <image>
#
# Starts its own PostgreSQL, so it needs only Docker, with ports 4000 and 5432
# free. Both containers are removed on exit, after the app's logs are printed.
set -euo pipefail

image="${1:?image to test}"

cleanup() {
  echo "--- application logs"
  docker logs project_name 2>&1 || true
  docker rm -fv project_name project_name_smoke_db >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name project_name_smoke_db --network host \
  -e POSTGRES_USER=project_name \
  -e POSTGRES_PASSWORD=project_name_test_pw \
  -e POSTGRES_DB=project_name_smoke \
  mirror.gcr.io/library/postgres:16-alpine >/dev/null

ready=
for _ in $(seq 1 30); do
  # -h forces TCP: the image's temporary init server listens on a socket only.
  if docker exec project_name_smoke_db pg_isready -q -h 127.0.0.1 -U project_name -d project_name_smoke; then
    ready=1
    break
  fi
  sleep 2
done
if [ -z "$ready" ]; then
  echo "::error::PostgreSQL never became ready"
  docker logs project_name_smoke_db
  exit 1
fi

docker run -d --name project_name --network host \
  -e NODE_ENV=production \
  -e PORT=4000 \
  -e 'DATABASE_URL=postgresql://project_name:project_name_test_pw@localhost:5432/project_name_smoke?schema=public' \
  -e JWT_SECRET=ci-smoke-secret-not-for-production-0123456789 \
  "$image" sh -c 'npx prisma migrate deploy && exec node dist/index.js'

healthy=
for _ in $(seq 1 30); do
  if curl -fsS http://localhost:4000/healthz; then healthy=1; break; fi
  [ "$(docker inspect -f '{{.State.Running}}' project_name)" = true ] || break
  sleep 2
done
if [ -z "$healthy" ]; then
  echo "::error::Container never served /healthz"
  exit 1
fi

response=$(curl -fsS http://localhost:4000/graphql \
  -H 'content-type: application/json' \
  -d '{"query":"mutation { login(input: {email: \"smoke@example.com\", password: \"not-a-real-password\"}) { token } }"}')
echo "$response"
if ! echo "$response" | grep -q 'BAD_USER_INPUT'; then
  echo "::error::GraphQL login mutation did not reach the database"
  exit 1
fi

docker stop --time 20 project_name
exit_code=$(docker inspect -f '{{.State.ExitCode}}' project_name)
if [ "$exit_code" != 0 ]; then
  echo "::error::Container exited with code $exit_code on SIGTERM"
  exit 1
fi
