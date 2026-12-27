# Copilot Instructions

## Repository overview

Gada Electronics is a Node.js 20+ Express store with MongoDB. It is a deliberately small application paired with a broader DevOps implementation for Docker, CI/CD, AWS/Terraform, Ansible, and Kubernetes.

- `src/server.js` is the process entry point: initialize tracing, connect to MongoDB, listen on `PORT`, serve Prometheus metrics, and handle SIGTERM/SIGINT.
- `src/app.js` assembles the Express middleware and routers. Browser assets are plain HTML/CSS/JavaScript in `public/`; there is no frontend build step.
- `src/routes/` contains the REST API. Routers use `asyncHandler`, JWT authentication, role checks, validation helpers, and shared business metrics.
- `src/models/` contains Mongoose schemas for users, products, carts, orders, payment sessions, and delivery addresses.
- `src/config.js` is the complete environment-variable configuration surface.
- `tests/` contains Jest/Supertest API and focused tracing/payment/error tests.

The runtime has two network surfaces: the Express app on `PORT` (default `3000`) and an internal Prometheus listener on `METRICS_PORT` (default `9464`, `/metrics`). Do not expose `/metrics` through nginx or public ingress.

## Build and run commands

Use Node.js 20+; the Docker/CI runtime uses Node 22.

```powershell
npm install
Copy-Item .env.example .env
npm run seed
npm run dev
```

Local development needs MongoDB. For Docker Compose, which publishes only nginx on port 8080:

```powershell
docker compose up -d --build
docker compose ps
docker compose logs -f app
docker compose down
```

`docker compose down -v` deletes the MongoDB volume. The app container runs as the non-root `node` user and does not install or run npm.

The Docker image is built with:

```powershell
docker build --build-arg APP_VERSION=<tag-or-SHA> -t gada-electronics:dev .
```

## Test and lint commands

```powershell
npm test
npm run lint
```

Tests use Jest with `tests/env.js` loaded before application modules. They run serially and use `mongodb-memory-server` unless `TEST_MONGO_URI` is set.

Run one test file:

```powershell
npm test -- tests/api.test.js
npm test -- tests/payment-provider.test.js
```

Run one named test or describe block:

```powershell
npm test -- tests/api.test.js -t "registers a customer"
npm test -- tests/api.test.js -t "checkout"
```

To test against a MongoDB service instead of the downloaded in-memory binary:

```powershell
$env:TEST_MONGO_URI="mongodb://localhost:27017/gada_test"
npm test
Remove-Item Env:TEST_MONGO_URI
```

CI runs Node 22, `npm ci`, `npm run lint`, `npm test`, builds the Docker image, and scans the image plus filesystem for secrets/misconfigurations.

## Infrastructure commands

Terraform state and environment directories are separate:

- `infra/bootstrap/` bootstraps shared AWS/Terraform resources.
- `infra/cicd/` creates the read-only CI planning role.
- `infra/envs/k3s/` provisions the AWS/k3s environment.
- `infra/envs/backups/` manages backup infrastructure.

For a changed Terraform directory:

```powershell
cd infra/envs/k3s
terraform fmt -check -recursive
terraform init -input=false -backend-config="bucket=gada-tfstate-660880134652"
terraform validate
terraform plan -input=false
```

CI plans `cicd`, `backups`, and `k3s` read-only on pull requests; never introduce apply credentials or state-changing behavior into that plan workflow.

The Ansible entry point is `ansible/playbooks/site.yml`. It applies base and Docker setup to all hosts, the data stack to `data` hosts, and the app/nginx deployment to `app` hosts. Vault files and generated inventory contain environment-specific data; do not add plaintext secrets to templates or committed variable files.

## Configuration and deployment conventions

- Read application settings only through `src/config.js`; do not scatter `process.env` reads into routes.
- `NODE_ENV=production` requires a real `JWT_SECRET` and `JWT_SECRET=dev-only-secret-change-me` is rejected.
- `PAYMENTS_ENABLED=true` requires Razorpay Test Mode credentials. Never commit live credentials.
- `APP_VERSION` is the image tag or commit SHA shown by `/health`.
- Tracing starts before application modules load only when `OTEL_EXPORTER_OTLP_ENDPOINT` is set. Tracing and Prometheus metrics are separate; tracing emits no second metrics set.
- Use the existing JSON stdout logger and the request ID attached by middleware. Do not write application log files.

## API and data conventions

- Mount routes in `src/app.js` and keep `/api` JSON behavior through `src/routes/`.
- Public health endpoints are `/health` and `/ready`; `/health` is liveness, `/ready` checks MongoDB.
- Bearer tokens are verified by `src/middleware/auth.js`. Admin-only mutations use `requireRole('admin')`; owner/admin order reads must preserve the existing not-found-for-unauthorized behavior.
- Registration ignores any role supplied by the client. Password hashing and JWT signing belong in `src/routes/auth.js`.
- Validate all external input, including query values and route IDs. MongoDB ObjectIds and delivery addresses use the shared helpers in `src/validate.js`.
- Express 100 KB JSON input limits and Helmet security headers are configured in `src/app.js`.
- Use Mongoose models and conditional updates. Stock reservation and payment fulfillment are intentionally non-transactional because standalone MongoDB is used; preserve the rollback/manual-refund behavior in `src/routes/orders.js` and `src/routes/payments.js`.
- Order status transitions are explicitly constrained. COD is marked paid when delivered; online payment verification must occur server-side before order creation.

## Test conventions

- Keep tests in `tests/*.test.js` and use Supertest against `createApp()`.
- Database tests must use `tests/db.js` lifecycle helpers: `connect`, `clear`, and `disconnect`.
- `tests/env.js` sets test-only environment values before config modules load.
- Mock external payment providers and OpenTelemetry SDKs in Jest; do not require live Razorpay or a collector from unit tests.
- For rate-limit behavior, create a test app with `authRateLimits` overrides instead of changing production limits.
