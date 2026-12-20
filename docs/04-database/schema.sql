-- Эталон для пустой тестовой БД PostgreSQL 16+ с правом установки btree_gist.
-- Переносить в Alembic по модулям. Не запускать поверх существующей системы.
BEGIN;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE SCHEMA awf;
SET LOCAL search_path = awf, public;
CREATE FUNCTION tenant() RETURNS uuid LANGUAGE sql STABLE AS $$
 SELECT nullif(current_setting('awf.org',true),'')::uuid
$$;
CREATE TABLE users (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), email text NOT NULL UNIQUE CHECK(email=lower(btrim(email))),
 password_hash text NOT NULL, verified_at timestamptz, disabled_at timestamptz,
 is_platform_admin boolean NOT NULL DEFAULT false, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE sessions (
 token_hash bytea PRIMARY KEY, user_id uuid NOT NULL REFERENCES users, csrf_hash bytea NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(), last_seen timestamptz NOT NULL DEFAULT now(),
 expires_at timestamptz NOT NULL, revoked_at timestamptz
);
CREATE INDEX ON sessions(user_id) WHERE revoked_at IS NULL;
CREATE TABLE auth_tokens (
 token_hash bytea PRIMARY KEY, user_id uuid NOT NULL REFERENCES users, purpose text NOT NULL CHECK(purpose IN ('verify','reset')),
 expires_at timestamptz NOT NULL, consumed_at timestamptz
);
CREATE TABLE provider_flags (provider text PRIMARY KEY, enabled boolean NOT NULL, model_allowlist text[] NOT NULL);
CREATE TABLE organizations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL, description text NOT NULL DEFAULT '',
 timezone text NOT NULL, contacts jsonb NOT NULL DEFAULT '{}', currency char(3) NOT NULL DEFAULT 'RUB',
 state text NOT NULL DEFAULT 'active' CHECK(state IN ('active','suspended','archived')),
 settings jsonb NOT NULL DEFAULT '{}', revision integer NOT NULL DEFAULT 1, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE platform_audit (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, actor uuid REFERENCES users, target uuid,
 action text NOT NULL, request_id uuid NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE memberships (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  user_id uuid NOT NULL REFERENCES users,
  role text NOT NULL CHECK(role IN ('owner','admin','operator','viewer')),
  UNIQUE(organization_id,user_id)
);
CREATE UNIQUE INDEX ON memberships (organization_id,role) WHERE role='owner';

CREATE TABLE invitations (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  email text NOT NULL,
  role text NOT NULL CHECK(role IN ('admin','operator','viewer')),
  token_hash bytea NOT NULL UNIQUE,
  expires_at timestamptz NOT NULL,
  used_at timestamptz,
  revoked_at timestamptz
);

CREATE TABLE knowledge_bases (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  name text NOT NULL,
  archived_at timestamptz,
  UNIQUE(organization_id,name)
);

CREATE TABLE documents (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  base_id uuid NOT NULL,
  FOREIGN KEY (organization_id,base_id) REFERENCES knowledge_bases(organization_id,id),
  title text NOT NULL,
  kind text NOT NULL CHECK(kind IN ('text','txt','md','faq')),
  content text NOT NULL CHECK(octet_length(content)<=1048576),
  revision integer NOT NULL DEFAULT 1,
  active_revision integer,
  status text NOT NULL CHECK(status IN ('pending','indexing','ready','failed','deleted')),
  error_code text
);
CREATE INDEX ON documents (organization_id,base_id,status);

CREATE TABLE chunks (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  document_id uuid NOT NULL,
  FOREIGN KEY (organization_id,document_id) REFERENCES documents(organization_id,id),
  revision integer NOT NULL,
  ordinal integer NOT NULL,
  body text NOT NULL,
  heading text,
  search tsvector GENERATED ALWAYS AS (to_tsvector('russian'::regconfig,body)) STORED,
  UNIQUE(organization_id,document_id,revision,ordinal)
);
CREATE INDEX ON chunks USING gin(search);

CREATE TABLE agents (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  name text NOT NULL,
  active boolean NOT NULL DEFAULT false,
  draft jsonb NOT NULL DEFAULT '{}',
  revision integer NOT NULL DEFAULT 1,
  published_id uuid,
  CHECK(NOT active OR published_id IS NOT NULL)
);

CREATE TABLE agent_versions (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  agent_id uuid NOT NULL,
  FOREIGN KEY (organization_id,agent_id) REFERENCES agents(organization_id,id),
  number integer NOT NULL,
  config jsonb NOT NULL,
  created_by uuid NOT NULL REFERENCES users,
  UNIQUE(organization_id,agent_id,number),
  UNIQUE(organization_id,agent_id,id)
);
ALTER TABLE agents ADD FOREIGN KEY (organization_id,id,published_id) REFERENCES agent_versions(organization_id,agent_id,id);

CREATE TABLE version_bases (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  version_id uuid NOT NULL,
  FOREIGN KEY (organization_id,version_id) REFERENCES agent_versions(organization_id,id),
  base_id uuid NOT NULL,
  FOREIGN KEY (organization_id,base_id) REFERENCES knowledge_bases(organization_id,id),
  UNIQUE(organization_id,version_id,base_id)
);

CREATE TABLE services (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  name text NOT NULL,
  price_minor bigint NOT NULL CHECK(price_minor>=0),
  duration_min integer NOT NULL CHECK(duration_min BETWEEN 1 AND 1440),
  active boolean NOT NULL DEFAULT true,
  revision integer NOT NULL DEFAULT 1,
  UNIQUE(organization_id,name)
);

CREATE TABLE resources (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  name text NOT NULL,
  active boolean NOT NULL DEFAULT true,
  revision integer NOT NULL DEFAULT 1,
  UNIQUE(organization_id,name)
);

CREATE TABLE resource_services (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  resource_id uuid NOT NULL,
  FOREIGN KEY (organization_id,resource_id) REFERENCES resources(organization_id,id),
  service_id uuid NOT NULL,
  FOREIGN KEY (organization_id,service_id) REFERENCES services(organization_id,id),
  UNIQUE(organization_id,resource_id,service_id),
  active boolean NOT NULL DEFAULT true
);
CREATE INDEX ON resource_services (organization_id,service_id,resource_id);

CREATE TABLE working_windows (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  resource_id uuid,
  FOREIGN KEY (organization_id,resource_id) REFERENCES resources(organization_id,id),
  weekday smallint NOT NULL CHECK(weekday BETWEEN 1 AND 7),
  starts time NOT NULL,
  ends time NOT NULL,
  CHECK(starts<ends)
);
CREATE INDEX ON working_windows (organization_id,resource_id,weekday);

CREATE TABLE exceptions (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  resource_id uuid,
  FOREIGN KEY (organization_id,resource_id) REFERENCES resources(organization_id,id),
  day date NOT NULL,
  windows jsonb NOT NULL CHECK(jsonb_typeof(windows)='array'),
  UNIQUE NULLS NOT DISTINCT(organization_id,resource_id,day)
);

CREATE TABLE customers (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  name text,
  phone_encrypted bytea,
  notes text,
  attributes jsonb NOT NULL DEFAULT '{}',
  last_seen timestamptz,
  revision integer NOT NULL DEFAULT 1
);
CREATE INDEX ON customers (organization_id,last_seen DESC,id);

CREATE TABLE bots (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  agent_id uuid NOT NULL,
  FOREIGN KEY (organization_id,agent_id) REFERENCES agents(organization_id,id),
  telegram_bot_id bigint NOT NULL UNIQUE,
  username text NOT NULL,
  token_encrypted bytea NOT NULL,
  key_version integer NOT NULL,
  webhook_secret_hash bytea,
  next_offset bigint NOT NULL DEFAULT 0,
  enabled boolean NOT NULL DEFAULT false,
  mode text NOT NULL CHECK(mode IN ('poll','webhook')),
  revision integer NOT NULL DEFAULT 1
);

CREATE TABLE identities (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  bot_id uuid NOT NULL,
  FOREIGN KEY (organization_id,bot_id) REFERENCES bots(organization_id,id),
  customer_id uuid NOT NULL,
  FOREIGN KEY (organization_id,customer_id) REFERENCES customers(organization_id,id),
  external_id text NOT NULL,
  UNIQUE(organization_id,bot_id,external_id),
  UNIQUE(organization_id,id,customer_id)
);

CREATE TABLE inbox (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  bot_id uuid NOT NULL,
  FOREIGN KEY (organization_id,bot_id) REFERENCES bots(organization_id,id),
  update_id bigint NOT NULL,
  event_type text NOT NULL,
  payload_encrypted bytea,
  processed_at timestamptz,
  UNIQUE(organization_id,bot_id,update_id)
);

CREATE TABLE conversations (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  identity_id uuid NOT NULL,
  FOREIGN KEY (organization_id,identity_id) REFERENCES identities(organization_id,id),
  agent_id uuid NOT NULL,
  FOREIGN KEY (organization_id,agent_id) REFERENCES agents(organization_id,id),
  state text NOT NULL CHECK(state IN ('ai','waiting','human','closed')),
  epoch bigint NOT NULL DEFAULT 0,
  last_seq bigint NOT NULL DEFAULT 0,
  assignee uuid,
  last_activity timestamptz NOT NULL DEFAULT now(),
  task jsonb NOT NULL DEFAULT '{}',
  FOREIGN KEY(organization_id,assignee) REFERENCES memberships(organization_id,user_id),
  CHECK((state='human')=(assignee IS NOT NULL)),
  customer_id uuid NOT NULL,
  FOREIGN KEY(organization_id,identity_id,customer_id) REFERENCES identities(organization_id,id,customer_id),
  UNIQUE(organization_id,id,customer_id)
);
CREATE UNIQUE INDEX ON conversations (organization_id,identity_id) WHERE state<>'closed';
CREATE INDEX ON conversations (organization_id,state,last_activity DESC,id);

CREATE TABLE messages (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  conversation_id uuid NOT NULL,
  FOREIGN KEY (organization_id,conversation_id) REFERENCES conversations(organization_id,id),
  inbox_id uuid,
  FOREIGN KEY (organization_id,inbox_id) REFERENCES inbox(organization_id,id),
  seq bigint NOT NULL,
  role text NOT NULL CHECK(role IN ('customer','assistant','operator','system','tool')),
  body text NOT NULL,
  actor uuid REFERENCES users,
  UNIQUE(organization_id,conversation_id,seq),
  UNIQUE(organization_id,inbox_id)
);

CREATE TABLE handoffs (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  conversation_id uuid NOT NULL,
  FOREIGN KEY (organization_id,conversation_id) REFERENCES conversations(organization_id,id),
  reason text NOT NULL,
  claimed_at timestamptz,
  closed_at timestamptz,
  operator_id uuid REFERENCES users
);
CREATE UNIQUE INDEX ON handoffs (organization_id,conversation_id) WHERE closed_at IS NULL;

CREATE TABLE appointments (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  customer_id uuid NOT NULL,
  FOREIGN KEY (organization_id,customer_id) REFERENCES customers(organization_id,id),
  service_id uuid NOT NULL,
  FOREIGN KEY (organization_id,service_id) REFERENCES services(organization_id,id),
  resource_id uuid NOT NULL,
  FOREIGN KEY (organization_id,resource_id) REFERENCES resources(organization_id,id),
  conversation_id uuid,
  FOREIGN KEY (organization_id,conversation_id) REFERENCES conversations(organization_id,id),
  number bigint GENERATED ALWAYS AS IDENTITY,
  status text NOT NULL CHECK(status IN ('confirmed','in_progress','completed','cancelled','no_show')),
  starts_at timestamptz NOT NULL,
  ends_at timestamptz NOT NULL,
  blocked_until timestamptz NOT NULL,
  CHECK(starts_at<ends_at AND ends_at<=blocked_until),
  price_minor bigint NOT NULL CHECK(price_minor>=0),
  currency char(3) NOT NULL,
  service_name text NOT NULL,
  timezone text NOT NULL,
  revision integer NOT NULL DEFAULT 1,
  cancel_reason text,
  command_id uuid NOT NULL,
  UNIQUE(organization_id,command_id),
  UNIQUE(organization_id,number),
  FOREIGN KEY(organization_id,resource_id,service_id) REFERENCES resource_services(organization_id,resource_id,service_id),
  FOREIGN KEY(organization_id,conversation_id,customer_id) REFERENCES conversations(organization_id,id,customer_id),
  EXCLUDE USING gist (organization_id WITH =,resource_id WITH =,tstzrange(starts_at,blocked_until,'[)') WITH &&) WHERE (status IN ('confirmed','in_progress','completed','no_show'))
);
CREATE INDEX ON appointments (organization_id,starts_at,id);
CREATE INDEX ON appointments (organization_id,customer_id,starts_at DESC);

CREATE TABLE appointment_events (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  appointment_id uuid NOT NULL,
  FOREIGN KEY (organization_id,appointment_id) REFERENCES appointments(organization_id,id),
  action text NOT NULL,
  actor_id uuid REFERENCES users,
  before_state jsonb,
  after_state jsonb NOT NULL,
  request_id uuid NOT NULL
);
CREATE INDEX ON appointment_events (organization_id,appointment_id,created_at);

CREATE TABLE proposals (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  conversation_id uuid NOT NULL,
  FOREIGN KEY (organization_id,conversation_id) REFERENCES conversations(organization_id,id),
  appointment_id uuid,
  FOREIGN KEY (organization_id,appointment_id) REFERENCES appointments(organization_id,id),
  operation text NOT NULL CHECK(operation IN ('create','cancel','move')),
  snapshot jsonb NOT NULL,
  nonce_hash bytea NOT NULL UNIQUE,
  epoch bigint NOT NULL,
  status text NOT NULL CHECK(status IN ('offered','review','done','rejected','expired','conflict')),
  expires_at timestamptz NOT NULL,
  customer_confirmed_at timestamptz,
  reviewer uuid REFERENCES users,
  CHECK(status NOT IN ('review','done') OR customer_confirmed_at IS NOT NULL),
  CHECK(status<>'done' OR appointment_id IS NOT NULL)
);
CREATE UNIQUE INDEX ON proposals (organization_id,conversation_id) WHERE status IN ('offered','review');

CREATE TABLE playgrounds (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  agent_id uuid NOT NULL,
  FOREIGN KEY (organization_id,agent_id) REFERENCES agents(organization_id,id),
  owner_id uuid NOT NULL REFERENCES users,
  state jsonb NOT NULL DEFAULT '{}',
  expires_at timestamptz NOT NULL,
  revision integer NOT NULL DEFAULT 1
);
CREATE INDEX ON playgrounds (organization_id,owner_id,expires_at);

CREATE TABLE runs (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  message_id uuid NOT NULL,
  FOREIGN KEY (organization_id,message_id) REFERENCES messages(organization_id,id),
  version_id uuid NOT NULL,
  FOREIGN KEY (organization_id,version_id) REFERENCES agent_versions(organization_id,id),
  request_id uuid NOT NULL,
  epoch bigint NOT NULL,
  status text NOT NULL,
  model text NOT NULL,
  finished_at timestamptz,
  error_code text,
  UNIQUE(organization_id,message_id)
);
CREATE INDEX ON runs (organization_id,request_id);

CREATE TABLE tool_calls (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  run_id uuid NOT NULL,
  FOREIGN KEY (organization_id,run_id) REFERENCES runs(organization_id,id),
  call_key text NOT NULL,
  tool text NOT NULL,
  safe_args jsonb NOT NULL,
  safe_result jsonb,
  outcome text NOT NULL,
  duration_ms integer,
  UNIQUE(organization_id,run_id,call_key)
);

CREATE TABLE usage (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  run_id uuid,
  FOREIGN KEY (organization_id,run_id) REFERENCES runs(organization_id,id),
  playground_id uuid,
  FOREIGN KEY (organization_id,playground_id) REFERENCES playgrounds(organization_id,id),
  provider text NOT NULL,
  model text NOT NULL,
  attempt_id uuid NOT NULL,
  input_tokens integer CHECK(input_tokens>=0),
  output_tokens integer CHECK(output_tokens>=0),
  duration_ms integer NOT NULL,
  outcome text NOT NULL,
  UNIQUE(organization_id,attempt_id),
  CHECK(num_nonnulls(run_id,playground_id)=1)
);
CREATE INDEX ON usage (organization_id,created_at,provider);

CREATE TABLE budgets (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  period_start timestamptz NOT NULL,
  scope text NOT NULL,
  reserved bigint NOT NULL DEFAULT 0 CHECK(reserved>=0),
  spent bigint NOT NULL DEFAULT 0 CHECK(spent>=0),
  cap bigint NOT NULL CHECK(cap>=0),
  UNIQUE(organization_id,scope,period_start)
);

CREATE TABLE idempotency (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  principal text NOT NULL,
  operation text NOT NULL,
  key uuid NOT NULL,
  request_hash bytea NOT NULL,
  response jsonb,
  http_status integer,
  expires_at timestamptz NOT NULL,
  UNIQUE(organization_id,principal,operation,key)
);

CREATE TABLE jobs (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  kind text NOT NULL,
  dedup_key text NOT NULL,
  payload jsonb NOT NULL,
  state text NOT NULL CHECK(state IN ('ready','leased','done','dead')),
  available_at timestamptz NOT NULL DEFAULT now(),
  lease_until timestamptz,
  lease_id uuid,
  attempts integer NOT NULL DEFAULT 0,
  error_code text,
  UNIQUE(organization_id,kind,dedup_key)
);
CREATE INDEX ON jobs (organization_id,available_at,id) WHERE state='ready';
CREATE INDEX ON jobs (organization_id,lease_until) WHERE state='leased';

CREATE TABLE outbox (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  message_id uuid NOT NULL,
  FOREIGN KEY (organization_id,message_id) REFERENCES messages(organization_id,id),
  dedup_key text NOT NULL,
  epoch bigint NOT NULL,
  state text NOT NULL CHECK(state IN ('ready','sending','sent','unknown','failed','suppressed')),
  remote_id text,
  payload_encrypted bytea,
  sent_at timestamptz,
  CHECK (state<>'sent' OR sent_at IS NOT NULL),
  attempts integer NOT NULL DEFAULT 0,
  available_at timestamptz NOT NULL DEFAULT now(),
  lease_until timestamptz,
  lease_id uuid,
  UNIQUE(organization_id,dedup_key)
);
CREATE INDEX ON outbox (organization_id,available_at,id) WHERE state='ready';

CREATE TABLE events (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  cursor bigint GENERATED ALWAYS AS IDENTITY,
  topic text NOT NULL,
  subject uuid NOT NULL,
  UNIQUE(organization_id,cursor)
);

CREATE TABLE audit (
  organization_id uuid NOT NULL REFERENCES organizations,
  id uuid NOT NULL DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,id),
  request_id uuid NOT NULL,
  actor text NOT NULL,
  action text NOT NULL,
  subject uuid,
  outcome text NOT NULL,
  safe_meta jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX ON audit (organization_id,request_id);
CREATE INDEX ON audit (organization_id,created_at DESC,id);

-- Установить политики только на данные организации. Глобальные таблицы закрыты отдельными GRANT.
DO $$
DECLARE rel text;
BEGIN
  FOREACH rel IN ARRAY ARRAY['memberships', 'invitations', 'knowledge_bases', 'documents', 'chunks', 'agents', 'agent_versions', 'version_bases', 'services', 'resources', 'resource_services', 'working_windows', 'exceptions', 'customers', 'bots', 'identities', 'inbox', 'conversations', 'messages', 'handoffs', 'appointments', 'appointment_events', 'proposals', 'playgrounds', 'runs', 'tool_calls', 'usage', 'budgets', 'idempotency', 'jobs', 'outbox', 'events', 'audit'] LOOP
    EXECUTE format('ALTER TABLE awf.%I ENABLE ROW LEVEL SECURITY',rel);
    EXECUTE format('ALTER TABLE awf.%I FORCE ROW LEVEL SECURITY',rel);
    EXECUTE format('CREATE POLICY scope ON awf.%I USING (organization_id=awf.tenant()) WITH CHECK (organization_id=awf.tenant())',rel);
  END LOOP;
END $$;
REVOKE ALL ON SCHEMA awf FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA awf FROM PUBLIC;
COMMIT;
