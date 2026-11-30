'use strict';

const { startTracing, shutdownTracing } = require('./tracing');

startTracing();

const mongoose = require('mongoose');
const config = require('./config');
const { createApp } = require('./app');
const { log } = require('./middleware/logger');
const { startMetricsServer } = require("./metrics");

async function main() {
  // Fail fast if the database is unreachable: a supervisor (systemd, Docker, Kubernetes) restarts us.
  await mongoose.connect(config.mongoUri, { serverSelectionTimeoutMS: 5000 });
  log('info', 'connected to MongoDB');

  const server = createApp().listen(config.port, () => {
    log('info', 'server listening', { port: config.port, env: config.env, version: config.appVersion });
  });
  startMetricsServer(Number(process.env.METRICS_PORT) || 9464);

  // Graceful shutdown: stop taking new connections, finish in-flight requests, close the database.
  // Docker and Kubernetes send SIGTERM before killing a container.
  const shutdown = (signal) => {
    log('info', 'shutting down', { signal });
    server.close(async () => {
      try {
        await mongoose.connection.close();
        await shutdownTracing();
        process.exit(0);
      } catch (err) {
        log('error', 'shutdown failed', { signal, error: err.message });
        process.exit(1);
      }
    });
    setTimeout(() => process.exit(1), 10000).unref();
  };
  process.on('SIGTERM', () => shutdown('SIGTERM'));
  process.on('SIGINT', () => shutdown('SIGINT'));
}

main().catch((err) => {
  console.error(JSON.stringify({ level: 'fatal', msg: 'failed to start', error: err.message }));
  process.exit(1);
});
