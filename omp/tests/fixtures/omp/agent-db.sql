-- OMP's agent.db credential table as packages/ai/src/auth/sqlite-credential-store.ts
-- creates it (schema v3), with rows of every kind the native reader must tell apart.
-- Rebuild the fixture: rm -f agent.db && sqlite3 agent.db < agent-db.sql
CREATE TABLE IF NOT EXISTS auth_credentials (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	provider TEXT NOT NULL,
	credential_type TEXT NOT NULL,
	data TEXT NOT NULL,
	salt TEXT DEFAULT NULL,
	disabled_cause TEXT DEFAULT NULL,
	identity_key TEXT DEFAULT NULL,
	created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)),
	updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER))
);
CREATE INDEX IF NOT EXISTS idx_auth_provider ON auth_credentials(provider);
INSERT INTO auth_credentials (provider, credential_type, data) VALUES ('anthropic', 'api_key', '{"key":"sk-ant-fixture"}');
INSERT INTO auth_credentials (provider, credential_type, data) VALUES ('anthropic', 'api_key', '{"key":"sk-ant-second"}');
INSERT INTO auth_credentials (provider, credential_type, data, salt) VALUES ('openai', 'api_key', 'q83vEjRWeJA=.c2VhbGVk', 'c2FsdA==');
INSERT INTO auth_credentials (provider, credential_type, data, disabled_cause) VALUES ('groq', 'api_key', '{"key":"gsk-old"}', 'revoked by user');
INSERT INTO auth_credentials (provider, credential_type, data, identity_key) VALUES ('github-copilot', 'oauth', '{"access":"gho-x","refresh":"ghr-y","expires":1767225600000}', 'acct:1');
INSERT INTO auth_credentials (provider, credential_type, data) VALUES ('local-llm', 'api_key', '{"key":"sk-local","source":"login"}');
INSERT INTO auth_credentials (provider, credential_type, data) VALUES ('mystery', 'api_key', '{"key":"sk-mystery"}');
