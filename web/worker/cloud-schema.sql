-- 仅对私有 CLOUD_DB 执行。验证码、挑战 ID 和待验证邮箱均只存独立用途的 HMAC。
CREATE TABLE IF NOT EXISTS cloud_login_codes (
  email_hash TEXT PRIMARY KEY,
  challenge_hash TEXT NOT NULL UNIQUE,
  code_hash TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  consumed INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS login_codes_expiry ON cloud_login_codes(expires_at);

CREATE TABLE IF NOT EXISTS cloud_users (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL UNIQUE,
  verified_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS cloud_sessions (
  access_hash TEXT PRIMARY KEY,
  refresh_hash TEXT NOT NULL UNIQUE,
  user_id TEXT NOT NULL REFERENCES cloud_users(id) ON DELETE CASCADE,
  access_expires_at INTEGER NOT NULL,
  refresh_expires_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sessions_expiry ON cloud_sessions(refresh_expires_at);
CREATE INDEX IF NOT EXISTS sessions_user ON cloud_sessions(user_id);

CREATE TABLE IF NOT EXISTS cloud_sync_snapshots (
  user_id TEXT NOT NULL REFERENCES cloud_users(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  client_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  snapshot TEXT NOT NULL,
  PRIMARY KEY (user_id, device_id)
);

CREATE TABLE IF NOT EXISTS cloud_rate_limits (
  bucket TEXT PRIMARY KEY,
  expires_at INTEGER NOT NULL,
  attempts INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS rate_expiry ON cloud_rate_limits(expires_at);
