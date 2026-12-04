/**
 * Typed application errors. The error handler maps these to safe HTTP responses;
 * internal messages/stack traces are NEVER exposed to clients.
 */
export enum ErrorCode {
  BAD_REQUEST = 'BAD_REQUEST',
  UNAUTHORIZED = 'UNAUTHORIZED',
  FORBIDDEN = 'FORBIDDEN',
  NOT_FOUND = 'NOT_FOUND',
  CONFLICT = 'CONFLICT',
  VALIDATION_FAILED = 'VALIDATION_FAILED',
  RATE_LIMITED = 'RATE_LIMITED',
  TENANT_MISMATCH = 'TENANT_MISMATCH',
  SUBSCRIPTION_REQUIRED = 'SUBSCRIPTION_REQUIRED',
  IDEMPOTENCY_CONFLICT = 'IDEMPOTENCY_CONFLICT',
  LOCKED = 'LOCKED',
  INTERNAL = 'INTERNAL',
  SERVICE_UNAVAILABLE = 'SERVICE_UNAVAILABLE',
  TIMEOUT = 'TIMEOUT',
}

export class AppError extends Error {
  public readonly code: ErrorCode;
  public readonly httpStatus: number;
  public readonly details?: unknown;
  public readonly exposeToClient: boolean;

  constructor(
    code: ErrorCode,
    messageAr: string,
    httpStatus: number,
    opts?: { details?: unknown; cause?: unknown; expose?: boolean },
  ) {
    super(messageAr);
    this.name = 'AppError';
    this.code = code;
    this.httpStatus = httpStatus;
    this.details = opts?.details;
    this.exposeToClient = opts?.expose ?? true;
    if (opts?.cause !== undefined) (this as Error & { cause?: unknown }).cause = opts.cause;
    Error.captureStackTrace?.(this, AppError);
  }
}

export class BadRequest extends AppError {
  constructor(msg = 'طلب غير صالح', details?: unknown) {
    super(ErrorCode.BAD_REQUEST, msg, 400, { details });
  }
}
export class Unauthorized extends AppError {
  constructor(msg = 'يجب تسجيل الدخول') {
    super(ErrorCode.UNAUTHORIZED, msg, 401);
  }
}
export class Forbidden extends AppError {
  constructor(msg = 'لا تملك صلاحية تنفيذ هذا الإجراء') {
    super(ErrorCode.FORBIDDEN, msg, 403);
  }
}
export class NotFound extends AppError {
  constructor(msg = 'العنصر المطلوب غير موجود') {
    super(ErrorCode.NOT_FOUND, msg, 404);
  }
}
export class Conflict extends AppError {
  constructor(msg = 'تعارض في البيانات', details?: unknown) {
    super(ErrorCode.CONFLICT, msg, 409, { details });
  }
}
export class ValidationFailed extends AppError {
  constructor(details: unknown, msg = 'بيانات غير مكتملة أو غير صالحة') {
    super(ErrorCode.VALIDATION_FAILED, msg, 422, { details });
  }
}
export class RateLimited extends AppError {
  constructor(msg = 'تم تجاوز الحد المسموح من الطلبات، حاول لاحقاً') {
    super(ErrorCode.RATE_LIMITED, msg, 429);
  }
}
export class ServiceUnavailable extends AppError {
  constructor(msg = 'الخدمة غير متاحة حالياً', cause?: unknown) {
    super(ErrorCode.SERVICE_UNAVAILABLE, msg, 503, { cause, expose: false });
  }
}
export class IdempotencyConflict extends AppError {
  constructor(msg = 'طلب مكرر بنفس مفتاح Idempotency') {
    super(ErrorCode.IDEMPOTENCY_CONFLICT, msg, 409);
  }
}
