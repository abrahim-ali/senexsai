/**
 * Structured logging with Pino. Secret-redaction is enforced at the serializer
 * level so tokens/passwords/keys can never leak into logs.
 */
import pino, { Logger } from 'pino';
import { config } from '../config';

const REDACT_PATHS = [
  'password',
  'newPassword',
  'currentPassword',
  'token',
  'accessToken',
  'refreshToken',
  'authorization',
  'req.headers.authorization',
  'req.headers.cookie',
  'res.headers["set-cookie"]',
  'password_hash',
  'key_hash',
  'secret',
  'secret_hash',
  'two_factor_secret',
  '*.password',
  '*.token',
  '*.secret',
];

let cached: Logger | undefined;

export function getLogger(): Logger {
  if (cached) return cached;
  cached = pino({
    level: config.LOG_LEVEL,
    redact: { paths: REDACT_PATHS, censor: '[REDACTED]' },
    base: { instance: config.INSTANCE_ID, env: config.NODE_ENV },
    timestamp: pino.stdTimeFunctions.isoTime,
  });
  return cached;
}

export const logger = new Proxy({} as Logger, {
  get(_t, prop, recv) {
    return Reflect.get(getLogger(), prop, recv);
  },
});
