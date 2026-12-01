'use strict';

jest.mock('@opentelemetry/sdk-node', () => ({
  NodeSDK: jest.fn().mockImplementation(() => ({
    start: jest.fn(),
    shutdown: jest.fn().mockResolvedValue(undefined),
  })),
}));
jest.mock('@opentelemetry/instrumentation-http', () => ({
  HttpInstrumentation: jest.fn().mockReturnValue('http'),
}));
jest.mock('@opentelemetry/instrumentation-express', () => ({
  ExpressInstrumentation: jest.fn().mockReturnValue('express'),
}));
jest.mock('@opentelemetry/instrumentation-mongodb', () => ({
  MongoDBInstrumentation: jest.fn().mockReturnValue('mongodb'),
}));
jest.mock('@opentelemetry/exporter-trace-otlp-grpc', () => ({
  OTLPTraceExporter: jest.fn().mockImplementation((options) => ({ options })),
}));

describe('tracing bootstrap', () => {
  beforeEach(() => {
    jest.resetModules();
    jest.clearAllMocks();
    delete process.env.OTEL_EXPORTER_OTLP_ENDPOINT;
    delete process.env.OTEL_SERVICE_NAME;
  });

  test('does not initialize tracing without an OTLP endpoint', () => {
    const { startTracing } = require('../src/tracing');
    const { NodeSDK } = require('@opentelemetry/sdk-node');

    startTracing();

    expect(NodeSDK).not.toHaveBeenCalled();
  });

  test('starts export with app instrumentation and shuts down the SDK', async () => {
    process.env.OTEL_EXPORTER_OTLP_ENDPOINT = 'http://collector:4317';
    process.env.OTEL_SERVICE_NAME = 'gada-test';
    const { startTracing, shutdownTracing } = require('../src/tracing');
    const { NodeSDK } = require('@opentelemetry/sdk-node');
    const { HttpInstrumentation } = require('@opentelemetry/instrumentation-http');
    const { ExpressInstrumentation } = require('@opentelemetry/instrumentation-express');
    const { MongoDBInstrumentation } = require('@opentelemetry/instrumentation-mongodb');

    startTracing();

    expect(NodeSDK).toHaveBeenCalledWith(expect.objectContaining({
      serviceName: 'gada-test',
      metricReaders: [],
      logRecordProcessors: [],
      traceExporter: { options: { url: 'http://collector:4317' } },
      instrumentations: [expect.any(Object), expect.any(Object), expect.any(Object)],
    }));
    expect(HttpInstrumentation).toHaveBeenCalledTimes(1);
    expect(ExpressInstrumentation).toHaveBeenCalledTimes(1);
    expect(MongoDBInstrumentation).toHaveBeenCalledWith({ enhancedDatabaseReporting: false });

    await shutdownTracing();
    expect(NodeSDK.mock.results[0].value.shutdown).toHaveBeenCalled();
  });
});
